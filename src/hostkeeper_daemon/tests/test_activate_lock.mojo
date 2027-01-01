# =============================================================================
# test_activate_lock.mojo -- `hostkeeper activate` and the state directory's lock: it runs only where no daemon runs, says which
# process holds the lock when one does, and takes a lock whose holder is gone with no flag. Also the three verbs on the command
# line, to their exit statuses.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/activate_lock.rs. Every test of the Rust file is ported, none is left out:
# activate_refuses_a_live_lock_holder_and_names_it, a_dead_holders_lock_is_taken_with_no_flag,
# activate_with_no_daemon_config_exits_with_the_config_status, the_three_verbs_run_from_the_command_line and
# the_verbs_take_the_daemons_grammars_and_defaults.
#
# Changes from the Rust: clap is not used, `parse` is the command line's parser and `run` is `cli::run` over captured streams,
# so the exit status is a number (not the Debug text of an `ExitCode`); `activate_with` takes the two streams and the host's
# ports are made by `FakeCliHost` over a `FakeCommandRunner` that is never asked. No process id is asked of the operating
# system: the daemon started in the test process writes its pid into the lock file, the test reads it back, and the pid of
# this process is `_sys.getpid`, the way the daemon asks (the link `/proc/self` on Linux, the package's `getpid` on a Mac). The Rust daemon
# writes the bare pid, the Mojo one `{pid:010}` and a newline, at offset 0 (a shorter pid already there is overwritten whole);
# `activate` reads either, so the file after a dead holder's lock is taken holds the fixed-width text of this process's pid.
# The lock held by a process that wrote no pid is `try_hold` on a second descriptor of the same file: a lock of one open file
# description conflicts with another's, in the same process. No test asserts a time.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import Version
from hostkeeper_daemon.cli import run
from hostkeeper_daemon.cli_parse import Command, parse
from hostkeeper_daemon.defaults import DEFAULT_CONFIG, DEFAULT_PACKAGES_DIR, DEFAULT_STATE_DIR
from hostkeeper_daemon.host_files import ConsoleFiles, HostFiles
from hostkeeper_daemon.local import EXIT_REFUSED, activate_with
from hostkeeper_daemon.local_args import ActivateArgs, LocalVerb
from hostkeeper_daemon.settings import EXIT_CONFIG, EXIT_LOCKED, LOCK_FILE
from hostkeeper_daemon.start import startup
from hostkeeper_daemon._sys import getpid
from hostkeeper_daemon.state_lock import try_hold
from hostkeeper_daemon.streams import Stream, Streams
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_cli import FakeCliHost
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon.testing_rig import PlainRig
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_steps._sys import chmod, mkdir_p, lstat, read_text, unlink, write_private


def _files(rig: PlainRig) -> HostFiles:
    """The host's files of the rig, none of them there."""
    return HostFiles(
        stores=rig.dir.join("stores.toml"),
        pki=rig.dir.join("pki"),
        console=Optional[ConsoleFiles](),
        repositories=Optional[String](),
        os_root=rig.dir.join("os"),
    )


struct _Said(Movable):
    """What `activate` said: its exit status, standard output and standard error."""

    var code: UInt8
    var out: String
    var err: String

    def __init__(out self, code: UInt8, var out_: String, var err: String):
        self.code = code
        self.out = out_^
        self.err = err^


def _activate(rig: PlainRig) raises -> _Said:
    """`hostkeeper activate --service web --version 1.0.0` on the rig, with its daemon put together as on a host: its exit status,
    standard output and standard error."""
    var args = ActivateArgs(rig.config, rig.state, rig.packages_dir, name("web"), Version.parse("1.0.0"), False)
    var out = Stream.buffer()
    var err = Stream.buffer()
    var code = activate_with(args, rig.settings(), _files(rig), FakeCliHost(FakeCommandRunner()), out, err)
    return _Said(code, out.text(), err.text())


# What `activate` says once it holds the lock, on a rig that keeps nothing of `web`.
comptime NOT_KEPT = "hostkeeper activate: refused: not_kept: web 1.0.0 is not kept on this host, which keeps none\n"


def _state_dir(rig: PlainRig) raises:
    """The state directory, mode 0700, as the daemon makes it."""
    mkdir_p(rig.state)
    chmod(rig.state, 0o700)


def _exists(path: String) raises -> Bool:
    """Whether anything is at `path`, a link included."""
    return Bool(lstat(path))


def _own_pid() raises -> Int:
    """The process id of this process, the way the daemon asks (Rust `process::id()`): `_sys.getpid`."""
    return getpid()


def _pid_in(lock: String) raises -> Int:
    """The pid the lock file at `lock` names: its text, with the zeros of its fixed width and the newline taken off."""
    return Int(String(read_text(lock).strip()))


def _padded(pid: Int) -> String:
    """`pid` as the Mojo daemon writes it in the lock file: ten digits and a newline."""
    var digits = String(pid)
    var out = String()
    for _ in range(10 - digits.byte_length()):
        out += "0"
    return out + digits + "\n"


def _exit_of(line: List[String]) raises -> UInt8:
    """The exit status of the command line `line`, run as the binary runs it (over captured streams)."""
    return run(parse(line), Streams.captured())


def _usage_exit(line: List[String]) raises -> UInt8:
    """The exit status of the usage error `line` is; a line that parses is an error of the test."""
    var refused = False
    var code = UInt8(0)
    try:
        _ = parse(line)
    except e:
        refused = True
        code = e.exit_code()
    assert_true(refused, msg="a usage error")
    return code


# Proves an activate that runs beside the daemon, or one that does not say who stops it: with a daemon started on the state
# directory, `activate` exits with the locked status and names the daemon's pid and the lock file (the pid is the one in the lock
# file, and is this process's); a lock held by a process that wrote no pid is named as another process; once the daemon is gone,
# `activate` takes the lock and goes on. Catches an activate that runs beside the daemon, or one that does not say who stops it.
def test_activate_refuses_a_live_lock_holder_and_names_it() raises:
    var rig = PlainRig.new("activate-locked", NoHook())
    var lock = rig.state + "/" + LOCK_FILE
    var started = startup(rig.settings(), rig.ports(), own_version())
    var pid = _pid_in(lock)
    assert_equal(pid, _own_pid())
    var live = _activate(rig)
    assert_equal(live.code, UInt8(EXIT_LOCKED))
    assert_equal(live.out, "")
    assert_equal(
        live.err,
        "hostkeeper activate: the daemon (pid " + String(pid) + ") holds " + lock + ": stop the daemon first\n",
    )
    started^.end()
    var gone = _activate(rig)
    assert_equal(gone.code, EXIT_REFUSED)
    assert_equal(gone.out, "")
    assert_equal(gone.err, NOT_KEPT)

    write_private(lock, String("").as_bytes())
    var held = try_hold(rig.state)
    assert_true(Bool(held), msg="the lock")
    var other = _activate(rig)
    held.take().release()
    assert_equal(other.code, UInt8(EXIT_LOCKED))
    assert_equal(other.out, "")
    assert_equal(other.err, "hostkeeper activate: another process holds " + lock + ": stop the daemon first\n")


# Proves an activate that needs a flag, or a hand, to take the lock of a daemon that died: the lock file names a pid no process
# has and nothing holds it; `activate` takes it with no flag, goes on, and the file names the activate's own pid after it.
# Catches an activate that needs a flag, or a hand, to take the lock of a daemon that died.
def test_a_dead_holders_lock_is_taken_with_no_flag() raises:
    var rig = PlainRig.new("activate-dead-holder", NoHook())
    _state_dir(rig)
    var lock = rig.state + "/" + LOCK_FILE
    write_private(lock, String("4194305\n").as_bytes())
    var said = _activate(rig)
    assert_equal(said.code, EXIT_REFUSED)
    assert_equal(said.out, "")
    assert_equal(said.err, NOT_KEPT)
    assert_equal(read_text(lock), _padded(_own_pid()))
    # The rig is used again here: the scratch directory goes with the rig, which Mojo drops after its last use.
    assert_true(_exists(rig.state), msg="the state directory is still there")


# Proves a daemon config that `activate` does not read as the daemon does: a config that is not there exits with the config
# status, before the state directory is made or locked. Catches a daemon config that `activate` does not read as the daemon does.
def test_activate_with_no_daemon_config_exits_with_the_config_status() raises:
    var rig = PlainRig.new("activate-no-config", NoHook())
    unlink(rig.config)
    var said = _activate(rig)
    assert_equal(said.code, UInt8(EXIT_CONFIG))
    assert_equal(said.out, "")
    assert_true(said.err.startswith("hostkeeper activate: " + rig.config + ": "), msg=said.err)
    assert_false(_exists(rig.state))


# Proves a verb the binary wires to its code: `activate` with a config that is not there exits with the config status; `pin` of a
# version the host does not keep exits refused and writes no pin; `unpin` of a service with no pin exits 0. Catches a verb the
# binary does not wire to its code.
def test_the_three_verbs_run_from_the_command_line() raises:
    var rig = PlainRig.new("activate-cli", NoHook())
    var missing = rig.dir.join("missing.toml")
    var activate: List[String] = [
        "hostkeeper",
        "activate",
        "--config",
        missing,
        "--state-dir",
        rig.state,
        "--packages-dir",
        rig.packages_dir,
        "--service",
        "web",
        "--version",
        "1.0.0",
        "--pin",
    ]
    assert_equal(_exit_of(activate), UInt8(EXIT_CONFIG))
    var pin: List[String] = [
        "hostkeeper",
        "pin",
        "--state-dir",
        rig.state,
        "--packages-dir",
        rig.packages_dir,
        "--service",
        "web",
        "--version",
        "1.0.0",
    ]
    assert_equal(_exit_of(pin), EXIT_REFUSED)
    assert_false(_exists(rig.dir.join("pins")))
    var unpin: List[String] = ["hostkeeper", "unpin", "--state-dir", rig.state, "--service", "web"]
    assert_equal(_exit_of(unpin), UInt8(0))


# Proves flags that take what the daemon would refuse, or defaults that are not the daemon's: a service or version that breaks
# its grammar is a usage error, and the directories default to the daemon's own. Catches flags that take what the daemon would
# refuse, or defaults that are not the daemon's.
def test_the_verbs_take_the_daemons_grammars_and_defaults() raises:
    var bad_service: List[String] = ["hostkeeper", "pin", "--service", "-web", "--version", "1.0.0"]
    var bad_version: List[String] = ["hostkeeper", "pin", "--service", "web", "--version", "1/0"]
    assert_equal(_usage_exit(bad_service), UInt8(2))
    assert_equal(_usage_exit(bad_version), UInt8(2))
    var line: List[String] = ["hostkeeper", "activate", "--service", "web", "--version", "1.0.0"]
    var parsed = parse(line)
    assert_equal(parsed.command.kind, Command.LOCAL)
    var verb = parsed.command.local.value().copy()
    assert_equal(verb.kind, LocalVerb.ACTIVATE)
    var args = verb.activate.value().copy()
    var settings = args.settings()
    assert_equal(settings.config, DEFAULT_CONFIG)
    assert_equal(settings.state_dir, DEFAULT_STATE_DIR)
    assert_equal(settings.packages_dir, DEFAULT_PACKAGES_DIR)
    assert_equal(settings.trusted_uid, UInt32(0))
    assert_false(args.pin)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
