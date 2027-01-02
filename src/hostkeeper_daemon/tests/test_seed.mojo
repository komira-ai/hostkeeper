# =============================================================================
# test_seed.mojo -- the first binary of the binary directory the daemon's unit starts `current` of: given by the start of
# `hostkeeper daemon` from the packaged binary, which then execs `current`. It is put in before the first start and never over a
# `current` that starts a binary.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/seed.rs, every test of it:
# the_first_start_puts_the_installed_binary_in_current_and_the_next_writes_nothing,
# the_start_never_moves_a_current_the_update_switched, the_start_repairs_a_dangling_current,
# a_start_cut_short_after_staging_is_finished_by_the_next,
# a_start_that_cannot_seed_writes_nothing_execs_nothing_and_says_why,
# a_binary_that_is_not_the_packaged_one_never_execs_current, the_command_line_of_the_packaged_binary_reaches_the_start,
# an_exec_that_fails_returns_its_error_and_the_start_names_current and
# a_current_linked_to_an_executable_elsewhere_is_started_in_place,
# an_image_with_lib_beside_it_is_seeded_as_a_runnable_directory_and_its_program_execed,
# a_current_that_is_a_runnable_directory_starts_and_is_not_seeded_over and
# an_image_lib_holding_what_is_not_a_file_is_refused_by_name and
# what_the_packaged_start_execs_is_current_when_it_names_no_runnable_directory (the runnable directory of
# docs/design/mojo-hostkeeper.md, step H33).
#
# Not ported: none. `OWN` is the version of this binary, `stamp.VERSION`. The exec of a test is a fake that records what it was
# given (the path, then the arguments joined by a space, as one line) and answers `NOT_RUN`; the one real exec is the failing one
# of an_exec_that_fails_returns_its_error_and_the_start_names_current. The Rust `cli::run_from` takes the process's exit code as a
# `Debug` text; here the status is a `UInt8`.
# =============================================================================

from hostkeeper_daemon._sys import stat_follow
from hostkeeper_daemon.cli import run_from
from hostkeeper_daemon.cli_notify import SystemdVars
from hostkeeper_daemon.exec import PackagedExec, RealExec, exec_program
from hostkeeper_daemon.packaged import PACKAGED_DEB, PACKAGED_PKG, PackagedError, exec_path, host_binaries, packaged_binaries
from hostkeeper_daemon.packaged import start as packaged_start
from hostkeeper_daemon.seed import SeedError, Seeded, seed
from hostkeeper_daemon.selfupdate_consts import binary_dir
from hostkeeper_daemon.settings import EXIT_CONFIG, EXIT_FAILED, EXIT_LOCKED
from hostkeeper_daemon.stamp import VERSION
from hostkeeper_daemon.state_lock import try_hold
from hostkeeper_daemon.streams import Streams
from hostkeeper_daemon.testing_assert import snapshot
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_steps._sys import IoError, chmod, join, lstat, mkdir_p, read_text, symlink, unlink, write_atomic
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.layout import Layout
from std.testing import TestSuite, assert_equal, assert_false, assert_true

comptime NOT_RUN = "the test does not run current"
"""What the exec of a test answers in place of running `current`: an exec returns only when it failed."""


# The arguments of the daemon the start is given, after the program's name.
def _daemon_args(state: String) -> List[String]:
    var args = List[String]()
    args.append("daemon")
    args.append("--state-dir")
    args.append(state)
    args.append("--notify-systemd")
    return args^


# `args` joined by a space.
def _joined(args: List[String]) -> String:
    var out = String()
    for i in range(len(args)):
        if i > 0:
            out += " "
        out += args[i]
    return out^


# An exec that runs nothing: it records each call as `<path>|<arguments joined by a space>` and returns an error, as an exec that
# could not be made returns. A handle: copies share the record.
struct _FakeExec(PackagedExec, Copyable, Movable):
    var calls: Notes

    def __init__(out self):
        self.calls = Notes()

    def exec(self, path: String, args: List[String]) -> IoError:
        self.calls.add(path + "|" + _joined(args))
        return IoError.other(NOT_RUN)


# How a start from the packaged binary ended: what it returned, and every exec it asked for.
struct _Started(Movable):
    var error: Optional[PackagedError]
    var execs: List[String]

    def __init__(out self, var error: Optional[PackagedError], var execs: List[String]):
        self.error = error^
        self.execs = execs^

    # The start reached `current`: it asked for one exec of it, with the daemon's arguments, and returned only what that exec
    # answered.
    def execed(self, current: String, state: String) -> Bool:
        if not self.error:
            return False
        ref error = self.error.value()
        if error.kind != PackagedError.EXEC or error.path != current or String(error.source) != NOT_RUN:
            return False
        return len(self.execs) == 1 and self.execs[0] == current + "|" + _joined(_daemon_args(state))

    def why(self) -> String:
        if self.error:
            return String(self.error.value())
        return String("no error")


# A scratch host: its state directory, and the binary its package installed, mode 0755, which is the image of the packaged start.
struct _Host(Movable):
    var scratch: Scratch
    var state: String
    var binary: String

    def __init__(out self, name: String) raises:
        var scratch = Scratch.new(name)
        var state = scratch.join("state")
        var binary = scratch.join("hostkeeper")
        write_atomic(scratch.path, "hostkeeper", String("the installed binary").as_bytes())
        chmod(binary, 0o755)
        self.scratch = scratch^
        self.state = state^
        self.binary = binary^

    def layout(self) -> Layout:
        return Layout.new(binary_dir(self.state))

    # `hostkeeper daemon` started from the packaged binary: the host's binary is the image and the one packaged path, and the exec
    # is recorded and answers `NOT_RUN`.
    def start(self) -> _Started:
        var exec = _FakeExec()
        var paths = List[String]()
        paths.append(self.binary)
        var error = packaged_start(self.binary, paths, self.state, String(VERSION), _daemon_args(self.state), exec)
        return _Started(error^, exec.calls.lines())

    # The bytes `current` starts.
    def started(self) raises -> String:
        return _read(self.layout().current_path())

    # Puts `text` in as version `version`, executable, and points `current` at it.
    def switched(self, version: String, text: String) raises:
        var leaf = "source-" + version
        write_atomic(self.scratch.path, leaf, text.as_bytes())
        var layout = self.layout()
        layout.stage(version, self.scratch.join(leaf))
        layout.switch(version)


def _read(path: String) raises -> String:
    return read_text(path)


def _mode(path: String) raises -> Int:
    var meta = stat_follow(path)
    assert_true(Bool(meta), msg="stat " + path)
    return Int(meta.value().mode) & 0o777


def _run(args: List[String], exe: String, packaged: List[String], exec: _FakeExec) -> UInt8:
    return run_from(args, exe, packaged, SystemdVars.none(), exec, Streams.captured())


# Proves a first start with something to start, a seed that keeps the binary directory closed to other accounts, a start that
# writes only once, and one that hands over to `current` instead of running as the daemon itself: the first start puts the
# installed binary in as this version, executable, `current` naming it, in directories of mode 0700, and execs `current` with its
# own arguments; the second finds `current` starting it, writes nothing (in place) and execs it again. Catches a first start with
# nothing to start, a seed that leaves the binary directory open to other accounts, a start that writes again (or moves `current`)
# on every later start, and one that runs as the daemon itself instead of handing over to `current`.
def test_the_first_start_puts_the_installed_binary_in_current_and_the_next_writes_nothing() raises:
    var host = _Host("seed-first")
    var started = host.start()
    assert_true(started.execed(host.layout().current_path(), host.state), msg=started.why())
    var layout = host.layout()
    assert_equal(layout.current().value(), String(VERSION))
    assert_false(Bool(layout.previous()))
    assert_equal(host.started(), "the installed binary")
    assert_equal(_mode(layout.version_path(String(VERSION))), 0o755)
    assert_equal(_mode(layout.dir()), 0o700)
    assert_equal(_mode(join(host.state, "hostkeeper")), 0o700)

    var before = snapshot(host.scratch.path)
    var again = host.start()
    assert_true(again.execed(host.layout().current_path(), host.state), msg=again.why())
    assert_true(snapshot(host.scratch.path) == before)
    _ = host^


# Proves a start that leaves hostkeeper's own update its binary directory: once an update switched `current` to another version,
# the start from the installed (older) binary writes nothing and execs `current`, which still starts the update's binary. Catches
# a start that takes the binary directory back from hostkeeper's own update.
def test_the_start_never_moves_a_current_the_update_switched() raises:
    var host = _Host("seed-updated")
    _ = host.start()
    host.switched("2.0.0", "the updated binary")
    var before = snapshot(host.scratch.path)
    var started = host.start()
    assert_true(started.execed(host.layout().current_path(), host.state), msg=started.why())
    assert_true(snapshot(host.scratch.path) == before)
    assert_equal(host.started(), "the updated binary")
    _ = host^


def _dangling(kase: String, named: String) raises:
    var host = _Host("seed-dangling-" + kase)
    host.switched(named, "a binary that went")
    unlink(host.layout().version_path(named))
    var started = host.start()
    assert_true(started.execed(host.layout().current_path(), host.state), msg=kase + ": " + started.why())
    assert_equal(host.started(), "the installed binary", msg=kase)
    _ = host^


# Proves a start that repairs a `current` that starts nothing: its version's file gone, or not executable, the start removes it,
# puts the installed binary in, whatever version the broken link named, its own version's included, and execs it; a `previous` is
# left as it is. Catches a binary directory left with a `current` that starts nothing, which would fail every start.
def test_the_start_repairs_a_dangling_current() raises:
    _dangling("other", "9.9.9")
    _dangling("own", String(VERSION))

    var host = _Host("seed-not-executable")
    host.switched("9.9.9", "not a program")
    var layout = host.layout()
    chmod(layout.version_path("9.9.9"), 0o644)
    host.switched("8.8.8", "the previous binary")
    chmod(layout.version_path("8.8.8"), 0o644)
    var started = host.start()
    assert_true(started.execed(host.layout().current_path(), host.state), msg=started.why())
    assert_equal(host.started(), "the installed binary")
    assert_equal(layout.previous().value(), "9.9.9")
    _ = host^


# Proves a start that a crash between staging and the switch leaves finished by the next: with the version staged and no
# `current`, the next start points `current` at it and execs it. Catches a start left unfinished for good by such a crash.
def test_a_start_cut_short_after_staging_is_finished_by_the_next() raises:
    var host = _Host("seed-crash")
    var layout = host.layout()
    mkdir_p(join(host.state, "hostkeeper"))
    layout.stage(String(VERSION), host.binary)
    assert_false(Bool(layout.current()))
    var started = host.start()
    assert_true(started.execed(host.layout().current_path(), host.state), msg=started.why())
    assert_equal(layout.current().value(), String(VERSION))
    assert_equal(host.started(), "the installed binary")
    _ = host^


# Proves a start that cannot seed says why and leaves the host as it was: with the state directory locked, it writes nothing,
# execs nothing and ends with the status of a locked start; with no binary to copy, or a `previous` that names this version with
# its file gone (which staging refuses to write over), it fails naming the path and execs nothing. Catches a start that writes
# under a running daemon, or that cannot say why it started nothing, or that execs a `current` it could not repair.
def test_a_start_that_cannot_seed_writes_nothing_execs_nothing_and_says_why() raises:
    var host = _Host("seed-locked")
    mkdir_p(host.state)
    var held = try_hold(host.state)
    assert_true(Bool(held), msg="hold the lock")
    var started = host.start()
    assert_true(Bool(started.error), msg="locked")
    ref locked = started.error.value()
    assert_true(locked.kind == PackagedError.SEED and locked.seed.kind == SeedError.LOCK, msg=String(locked))
    assert_equal(locked.exit_code(), EXIT_LOCKED)
    assert_equal(len(started.execs), 0)
    assert_false(Bool(lstat(join(host.state, "hostkeeper"))))
    held.take().release()
    _ = host^

    var bare = _Host("seed-no-binary")
    unlink(bare.binary)
    var none = bare.start()
    assert_true(Bool(none.error), msg="nothing to copy")
    ref nothing = none.error.value()
    assert_equal(nothing.exit_code(), EXIT_FAILED)
    assert_true(String(nothing).startswith(bare.binary + ": "), msg=String(nothing))
    assert_equal(len(none.execs), 0)
    assert_false(Bool(bare.layout().current()))
    assert_false(Bool(lstat(binary_dir(bare.state))), msg="nothing was made")
    _ = bare^

    var gone = _Host("seed-previous-gone")
    gone.switched(String(VERSION), "the old binary")
    gone.switched("2.0.0", "the updated binary")
    var layout = gone.layout()
    unlink(layout.version_path("2.0.0"))
    unlink(layout.version_path(String(VERSION)))
    var cut = gone.start()
    assert_true(Bool(cut.error), msg="previous names this version")
    ref refused = cut.error.value()
    assert_true(refused.kind == PackagedError.SEED and refused.seed.kind == SeedError.IO, msg=String(refused))
    assert_equal(refused.exit_code(), EXIT_FAILED)
    assert_equal(len(cut.execs), 0)
    assert_false(Bool(layout.current()), msg="the broken link is gone")
    _ = gone^


# Proves a start that never execs `current` from a binary that is not the packaged one, which would undo a self-update's hand-over
# or exec in a loop: a binary run from `versions/<version>` (or any other path) is none of the packaged paths, so the start seeds
# nothing and execs nothing and the daemon starts in this process; here it then stops at its missing config, exit 3. Catches a
# start that execs `current` from a binary that is not the packaged one.
def test_a_binary_that_is_not_the_packaged_one_never_execs_current() raises:
    var host = _Host("seed-not-packaged")
    host.switched(String(VERSION), "the binary of the update")
    var image = host.layout().version_path(String(VERSION))
    # The binary directory, which a start that execs nothing leaves as it was.
    var before = snapshot(host.layout().dir())
    var exec = _FakeExec()
    var args = _daemon_args(host.state)
    var own_list = List[String]()
    own_list.append(host.binary)
    assert_false(Bool(packaged_start(image, own_list, host.state, String(VERSION), args, exec)), msg="not packaged")
    assert_false(Bool(packaged_start(image, host_binaries(), host.state, String(VERSION), args, exec)))
    var config = host.scratch.join("no-config.toml")
    var command_line = List[String]()
    command_line.append("hostkeeper")
    command_line.append("daemon")
    command_line.append("--config")
    command_line.append(config)
    command_line.append("--state-dir")
    command_line.append(host.state)
    var code = _run(command_line, image, own_list, exec)
    assert_equal(code, UInt8(EXIT_CONFIG))
    assert_equal(len(exec.calls.lines()), 0)
    assert_true(snapshot(host.layout().dir()) == before)
    _ = host^


# Proves the command line reaching the packaged start with its own arguments and the start's exit status: `hostkeeper daemon`
# whose image is a packaged path seeds and execs `current` with exactly the arguments after the program's name, and ends with the
# status of what stopped it (an exec that returned is the failed start's); the packaged paths are the deb's and rpm's and the
# pkg's. Catches the command line not reaching the packaged start, or another argument list or exit status than the start's.
def test_the_command_line_of_the_packaged_binary_reaches_the_start() raises:
    var paths = packaged_binaries()
    assert_equal(len(paths), 2)
    assert_equal(paths[0], "/usr/bin/hostkeeper")
    assert_equal(paths[1], "/usr/local/bin/hostkeeper")
    assert_equal(paths[0], String(PACKAGED_DEB))
    assert_equal(paths[1], String(PACKAGED_PKG))
    var host = _Host("seed-command-line")
    var exec = _FakeExec()
    var command_line = List[String]()
    command_line.append("hostkeeper")
    command_line.extend(_daemon_args(host.state))
    var own_list = List[String]()
    own_list.append(host.binary)
    var code = _run(command_line, host.binary, own_list, exec)
    assert_equal(code, UInt8(EXIT_FAILED))
    var calls = exec.calls.lines()
    assert_equal(len(calls), 1)
    assert_equal(calls[0], host.layout().current_path() + "|" + _joined(_daemon_args(host.state)))
    assert_equal(host.started(), "the installed binary")
    _ = host^


# Proves an exec of the process that does not hide its failure: a `current` that cannot be run returns the error of the exec, and
# the start ends with it, naming `current`. Catches an exec that hides its failure.
def test_an_exec_that_fails_returns_its_error_and_the_start_names_current() raises:
    var host = _Host("seed-exec-fails")
    var missing = host.scratch.join("no-such-binary")
    var error = exec_program(missing, List[String]())
    assert_equal(error.kind, IoError.NOT_FOUND, msg=String(error))

    var current = host.layout().current_path()
    host.switched(String(VERSION), "#!/no/such/interpreter\n")
    var own_list = List[String]()
    own_list.append(host.binary)
    var failed = packaged_start(host.binary, own_list, host.state, String(VERSION), List[String](), RealExec())
    assert_true(Bool(failed), msg="the exec returned")
    ref returned = failed.value()
    assert_equal(returned.exit_code(), EXIT_FAILED)
    assert_true(returned.kind == PackagedError.EXEC, msg="not the exec's error: " + String(returned))
    assert_equal(returned.path, current)
    assert_true(
        String(returned).startswith(current + " could not be run in place of the packaged binary: "),
        msg=String(returned),
    )
    _ = host^


# Proves a `current` linked to an executable file elsewhere is neither replaced nor left unstarted: it starts the binary
# already, so the seed leaves it (`Seeded.IN_PLACE`) and the packaged start execs it. Catches a `current` that is a link to an
# executable file elsewhere being replaced or not started.
def test_a_current_linked_to_an_executable_elsewhere_is_started_in_place() raises:
    var host = _Host("seed-link-elsewhere")
    assert_true(seed(host.state, host.binary, String(VERSION)) == Seeded.SEEDED)
    assert_equal(host.started(), "the installed binary")
    # A version named by a link of its own to an executable file starts too.
    var other = host.scratch.join("elsewhere")
    write_atomic(host.scratch.path, "elsewhere", String("x").as_bytes())
    chmod(other, 0o755)
    var layout = host.layout()
    unlink(layout.current_path())
    symlink(other, layout.current_path())
    assert_true(seed(host.state, host.binary, String(VERSION)) == Seeded.IN_PLACE)
    var started = host.start()
    assert_true(started.execed(host.layout().current_path(), host.state), msg=started.why())
    _ = host^


# The image of `host` made a runnable directory: `lib/` beside it with two libraries. Returns the `lib/`.
def _runnable_image(host: _Host) raises -> String:
    var lib = host.scratch.join("lib")
    mkdir_p(lib)
    write_atomic(lib, "libb.dylib", String("lib b").as_bytes())
    write_atomic(lib, "liba.dylib", String("lib a").as_bytes())
    return lib^


# Proves a Mojo program installed by its package (the program and `lib/` beside it, docs/design/mojo-hostkeeper.md, step H33)
# is seeded with its libraries and exec'd by its own path: the first start stages the image and the files of its `lib/` as a
# runnable directory of this version, points `current` at it, and execs `versions/<version>/hostkeeper` by that path with its own
# arguments; the next start finds `current` starting it, writes nothing and execs the same program. Catches a program seeded as
# its file alone, which cannot load its libraries, or exec'd through `current`.
def test_an_image_with_lib_beside_it_is_seeded_as_a_runnable_directory_and_its_program_execed() raises:
    var host = _Host("seed-runnable")
    _ = _runnable_image(host)
    var program = join(host.layout().version_path(String(VERSION)), "hostkeeper")
    for _ in range(2):
        var started = host.start()
        assert_true(started.execed(program, host.state), msg=started.why())
    var layout = host.layout()
    assert_equal(layout.current().value(), String(VERSION))
    assert_equal(_read(program), "the installed binary")
    var lib = join(layout.version_path(String(VERSION)), "lib")
    assert_equal(_read(join(lib, "liba.dylib")), "lib a")
    assert_equal(_read(join(lib, "libb.dylib")), "lib b")
    layout.check_binary(String(VERSION))
    assert_equal(exec_path(layout), program, msg="the start execs the program by its own path")
    _ = host^


# Proves a runnable directory `current` is taken for one that starts, and not seeded over on every start: with `current` naming a
# runnable directory version the update switched to, the start from a packaged binary of one file writes nothing and execs that
# version's program. Catches a runnable directory `current` taken for one that starts nothing.
def test_a_current_that_is_a_runnable_directory_starts_and_is_not_seeded_over() raises:
    var host = _Host("seed-runnable-current")
    _ = host.start()
    write_atomic(host.scratch.path, "source-2.0.0", String("the updated program").as_bytes())
    write_atomic(host.scratch.path, "source-lib", String("a library").as_bytes())
    var libs = List[String]()
    libs.append(host.scratch.join("source-lib"))
    var layout = host.layout()
    layout.stage_runnable("2.0.0", host.scratch.join("source-2.0.0"), libs)
    layout.switch("2.0.0")
    var before = snapshot(host.scratch.path)
    assert_true(seed(host.state, host.binary, String(VERSION)) == Seeded.IN_PLACE)
    var started = host.start()
    assert_true(started.execed(join(layout.version_path("2.0.0"), "hostkeeper"), host.state), msg=started.why())
    assert_true(snapshot(host.scratch.path) == before)
    _ = host^


# Proves an image whose `lib/` holds what is not a file is refused by the name of the `lib/`: a directory in it, and a link that
# leads nowhere; for each the seed fails naming it, stages nothing and points no `current`, so the start does not exec. Catches
# such an image seeded as a runnable directory that cannot load, or as its file alone.
def test_an_image_lib_holding_what_is_not_a_file_is_refused_by_name() raises:
    for kase in [String("directory"), String("dangling")]:
        var host = _Host("seed-runnable-odd-" + kase)
        var lib = _runnable_image(host)
        if kase == "directory":
            mkdir_p(join(lib, "sub"))
        else:
            symlink("missing", join(lib, "dangling"))
        var started = host.start()
        assert_true(Bool(started.error), msg=kase + ": " + started.why())
        ref error = started.error.value()
        assert_true(
            error.kind == PackagedError.SEED and error.seed.kind == SeedError.IO and error.seed.path == lib,
            msg=kase + ": " + started.why(),
        )
        assert_equal(len(started.execs), 0, msg=kase)
        var layout = host.layout()
        assert_false(Bool(layout.current()), msg=kase)
        assert_false(Bool(lstat(layout.version_path(String(VERSION)))), msg=kase)
        _ = host^


# Proves the packaged start execs `current` itself when it names no runnable directory: with no binary directory, a `current` that
# names a version that is gone, one that is a file and not a link, and one that names a version of one file. Catches an exec of a
# path that is not there, in place of `current`, whose exec answers why it does not start.
def test_what_the_packaged_start_execs_is_current_when_it_names_no_runnable_directory() raises:
    var host = _Host("seed-exec-path")
    var layout = host.layout()
    assert_equal(exec_path(layout), layout.current_path(), msg="no directory")
    mkdir_p(join(layout.dir(), "versions"))
    symlink("versions/9.9.9", layout.current_path())
    assert_equal(exec_path(layout), layout.current_path(), msg="gone")
    unlink(layout.current_path())
    write_atomic(layout.dir(), "current", String("not a link").as_bytes())
    assert_equal(exec_path(layout), layout.current_path(), msg="a file")
    unlink(layout.current_path())
    host.switched("2.0.0", "a binary of one file")
    assert_equal(exec_path(layout), layout.current_path(), msg="one file")
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
