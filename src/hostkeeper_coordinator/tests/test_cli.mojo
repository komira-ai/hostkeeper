# =============================================================================
# test_cli.mojo -- the program `hostkeeper-coordinator` through `run_with`: what each command line prints, where, and the exit status.
# =============================================================================
#
# Ports the exits of crates/hostkeeper-coordinator/tests/config.rs (`the_flags_are_parsed_and_refused_as_the_usage_says`: the help,
# the version, no verb, `serve` alone; `the_binary_exits_2_on_a_file_that_holds_no_flags_and_names_it`) over a serve of the test's
# own, so that the flags it reads, the exit it passes on and the refusal it prints are held without a start (the start is
# test_start_line.mojo's and its neighbours').
#
# Differences from the Rust, stated:
# - `backup`, `restore` and `export` are refused by name, exit status 2, before the command line is read.
# - The serve is a `ServeRun` the test gives, `ProgramServe` being the real one.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.at_calls import OpenFlags, at_cwd, mkdirat, openat
from libc.fd_write_all import write_all_fd
from runtime_paths import test_tmpdir

from hostkeeper_coordinator.cli import ServeRun, file_store_verb, run_with
from hostkeeper_coordinator.flags_serve import ServeFlags
from hostkeeper_coordinator.start_error import StartError
from hostkeeper_coordinator.version import version_line


struct FakeServe(Movable, ServeRun):
    """A serve that counts its calls, remembers the last flags it was given, and either answers `code` or refuses with `refusal`."""

    var calls: Int
    var heartbeat_listen: String
    var ui_dir: String
    var code: Int
    var refusal: Optional[String]

    def __init__(out self, code: Int = 0):
        self.calls = 0
        self.heartbeat_listen = String()
        self.ui_dir = String()
        self.code = code
        self.refusal = None

    def serve(mut self, flags: ServeFlags) raises StartError -> Int:
        self.calls += 1
        self.heartbeat_listen = flags.heartbeat_listen.copy()
        self.ui_dir = flags.ui_dir.or_else("")
        if self.refusal:
            raise StartError.other(self.refusal.value())
        return self.code


@fieldwise_init
struct Run(Copyable, Movable):
    """What one run printed, and its exit status."""

    var status: Int
    var out: String
    var err: String


def _args(*words: String) -> List[String]:
    var out = List[String]()
    for word in words:
        out.append(word.copy())
    return out^


def _run(args: List[String], mut serve: FakeServe) -> Run:
    var out = String()
    var err = String()
    var status = run_with(args, serve, out, err)
    return Run(status, out^, err^)


def _scratch(name: String) raises -> String:
    var dir = test_tmpdir() + "/coordinator_cli_" + name
    _ = mkdirat(at_cwd(), dir, 0o700)
    return dir^


def _write(path: String, text: String) raises:
    var fd = openat(at_cwd(), path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, 0o600)
    var bytes = List[UInt8](text.as_bytes())
    _ = write_all_fd(fd.raw(), Span(bytes), "write " + path)
    _ = fd^


def _serve_args() -> List[String]:
    return _args(
        "serve",
        "--heartbeat-listen",
        "192.0.2.10:8443",
        "--private-listen",
        "127.0.0.1:8444",
        "--tls-cert",
        "/c",
        "--tls-key",
        "/k",
        "--client-ca",
        "/ca",
        "--oidc-config",
        "/o",
        "--database-dsn-file",
        "/dsn",
        "--halt-marker-file",
        "/halt",
    )


# Proves: the verbs of the file store are refused by name with the exact sentence on standard error, nothing on standard output,
# exit status 2, and the serve is not reached, whatever follows the verb. Catches: a verb of the file store that is parsed as
# an unknown subcommand (another text) or one that does something.
def test_the_verbs_of_the_file_store_are_refused_by_name_with_exit_2() raises:
    for verb in ["backup", "restore", "export"]:
        var serve = FakeServe()
        var run = _run(_args(verb, "--out", "/x"), serve)
        assert_equal(run.status, 2)
        assert_equal(run.out, "")
        assert_equal(
            run.err,
            String(
                "hostkeeper-coordinator: ", verb, " is not served by this build: the file store and its verbs stay with the Rust release\n"
            ),
        )
        assert_equal(serve.calls, 0)
    assert_true(file_store_verb("backup"))
    assert_false(file_store_verb("serve"))
    assert_false(file_store_verb("Backup"))
    assert_false(file_store_verb(""))


# Proves: `--version` prints `hostkeeper-coordinator <version>+<commit>` and a line end on standard output, nothing on standard
# error, exit status 0. Catches: a version printed to the wrong stream or with another exit.
def test_the_version_is_printed_on_standard_output_with_exit_0() raises:
    var serve = FakeServe()
    var run = _run(_args("--version"), serve)
    assert_equal(run.status, 0)
    assert_equal(run.out, version_line() + "\n")
    assert_equal(run.err, "")
    assert_equal(serve.calls, 0)


# Proves: `--help` of the program and of `serve` are printed on standard output with exit status 0 and name the verbs and flags; and
# the serve is not reached. Catches: a help on standard error, or a help that starts the serve.
def test_the_help_is_printed_on_standard_output_with_exit_0() raises:
    var serve = FakeServe()
    var top = _run(_args("--help"), serve)
    assert_equal(top.status, 0)
    assert_equal(top.err, "")
    assert_true("Usage: hostkeeper-coordinator" in top.out, top.out)
    assert_true("ssh-ca" in top.out)
    assert_true("check-ca" in top.out)
    var verb = _run(_args("serve", "--help"), serve)
    assert_equal(verb.status, 0)
    assert_equal(verb.err, "")
    assert_true("--heartbeat-listen" in verb.out, verb.out)
    assert_equal(serve.calls, 0)


# Proves: no verb is refused with exit status 2, on standard error, naming the verbs; and `serve` with none of its flags is refused
# with exit status 2, naming the first required flag, and the serve is not reached. Catches: a bare run that starts, or one that
# prints its refusal on standard output.
def test_no_verb_and_serve_alone_are_refused_with_exit_2() raises:
    var serve = FakeServe()
    var none = _run(List[String](), serve)
    assert_equal(none.status, 2)
    assert_equal(none.out, "")
    assert_true(none.err.startswith("error: 'hostkeeper-coordinator' requires a subcommand"), none.err)
    var bare = _run(_args("serve"), serve)
    assert_equal(bare.status, 2)
    assert_equal(bare.out, "")
    assert_true(bare.err.startswith("error: the following required arguments were not provided:"), bare.err)
    assert_true("--heartbeat-listen <HEARTBEAT_LISTEN>" in bare.err, bare.err)
    var unknown = _run(_args("no-such-verb"), serve)
    assert_equal(unknown.status, 2)
    assert_equal(unknown.out, "")
    assert_true("no-such-verb" in unknown.err, unknown.err)
    assert_equal(serve.calls, 0)


# Proves: a serve with its flags reaches the serve once with the flags it was given, and its exit status is the program's, whatever
# it is; nothing is printed by the program itself. Catches: a serve that is given other flags, a status that is dropped, or output the
# program adds.
def test_a_serve_gets_its_flags_and_its_exit_status_is_the_programs() raises:
    var serve = FakeServe(7)
    var args = _serve_args()
    args.append("--ui-dir")
    args.append("/ui")
    var run = _run(args, serve)
    assert_equal(run.status, 7)
    assert_equal(run.out, "")
    assert_equal(run.err, "")
    assert_equal(serve.calls, 1)
    assert_equal(serve.heartbeat_listen, "192.0.2.10:8443")
    assert_equal(serve.ui_dir, "/ui")
    var zero = FakeServe(0)
    assert_equal(_run(_serve_args(), zero).status, 0)
    assert_equal(zero.calls, 1)


# Proves: a serve that does not start prints `hostkeeper-coordinator: <why>` and a line end on standard error, nothing on standard
# output, and exits 1. Catches: a refusal that exits 0 or 2, or one without the program's name.
def test_a_serve_that_does_not_start_prints_why_and_exits_1() raises:
    var serve = FakeServe()
    serve.refusal = Optional[String]("the reason, as the start words it")
    var run = _run(_serve_args(), serve)
    assert_equal(run.status, 1)
    assert_equal(run.out, "")
    assert_equal(run.err, "hostkeeper-coordinator: the reason, as the start words it\n")
    assert_equal(serve.calls, 1)


# Proves: a flag the command line has wrong is refused before the serve with exit status 2 in the parser's words, and a flag this
# build does not serve is refused by name with exit status 2, each on standard error. Catches: a refusal the serve sees, and one with
# another exit.
def test_a_refused_flag_is_refused_before_the_serve_with_exit_2() raises:
    var serve = FakeServe()
    var reload = _serve_args()
    reload.append("--tls-reload-secs")
    reload.append("0")
    var bad = _run(reload, serve)
    assert_equal(bad.status, 2)
    assert_equal(bad.out, "")
    assert_equal(
        bad.err,
        "error: invalid value '0' for '--tls-reload-secs <TLS_RELOAD_SECS>': 0 is not in 1..18446744073709551615\n\nFor more information, try '--help'.\n",
    )
    var state = _serve_args()
    state.append("--state-file")
    state.append("/s")
    var unserved = _run(state, serve)
    assert_equal(unserved.status, 2)
    assert_equal(unserved.out, "")
    assert_equal(
        unserved.err,
        "hostkeeper-coordinator: --state-file is not served by this build: it names a file of the file store, and this build keeps its state in the database of --database-dsn-file\n",
    )
    assert_equal(serve.calls, 0)


# Proves: `--config <file>` reads the flags from the file, which the serve is given; a file that is not there is refused with
# `hostkeeper-coordinator: --config <path>: <why>` on standard error and exit status 2, and a file that holds no flags names its
# key the same way. Catches: a file read after the parse, and a refusal without the prefix or with another exit.
def test_a_flags_file_is_read_and_its_refusals_exit_2_with_the_prefix() raises:
    var dir = _scratch("config")
    var file = dir + "/serve.toml"
    _write(
        file,
        (
            'heartbeat-listen = "192.0.2.77:8443"\nprivate-listen = "127.0.0.1:8444"\ntls-cert = "/c"\ntls-key = "/k"\nclient-ca = "/ca"\n'
            + 'oidc-config = "/o"\ndatabase-dsn-file = "/dsn"\nhalt-marker-file = "/halt"\n'
        ),
    )
    var serve = FakeServe(3)
    var run = _run(_args("serve", "--config", file), serve)
    assert_equal(run.status, 3)
    assert_equal(run.err, "")
    assert_equal(serve.calls, 1)
    assert_equal(serve.heartbeat_listen, "192.0.2.77:8443")

    var missing = dir + "/absent.toml"
    var gone = _run(_args("serve", "--config", missing), serve)
    assert_equal(gone.status, 2)
    assert_equal(gone.out, "")
    assert_equal(gone.err, String("hostkeeper-coordinator: --config ", missing, ": No such file or directory (os error 2)\n"))

    var empty = dir + "/empty.toml"
    _write(empty, "ui-dir = []\n")
    var invalid = _run(_args("serve", "--config", empty), serve)
    assert_equal(invalid.status, 2)
    assert_equal(
        invalid.err,
        String("hostkeeper-coordinator: --config ", empty, ": ui-dir: an empty array gives no flag; leave the key out\n"),
    )

    var twice = _run(_args("serve", "--config", file, "--config", file), serve)
    assert_equal(twice.status, 2)
    assert_equal(twice.err, "hostkeeper-coordinator: --config is given twice: the flags of serve come from one file\n")
    assert_equal(serve.calls, 1)


# Proves: the verbs `ssh-ca` and `check-ca` are run by their own code, not the serve: a check of files that are not there prints
# `hostkeeper-coordinator: ` and its reason on standard error and exits 1, and a bad flag of a verb exits 2. Catches: a verb that
# starts the serve, and one that drops its exit status.
def test_the_offline_verbs_are_run_and_keep_their_exits() raises:
    var dir = _scratch("verbs")
    var serve = FakeServe()
    var check = _run(_args("check-ca", "ssh", "--key-file", dir + "/no-key", "--public-file", dir + "/no-public"), serve)
    assert_equal(check.status, 1)
    assert_equal(check.out, "")
    assert_true(check.err.startswith("hostkeeper-coordinator: "), check.err)
    assert_true(check.err.endswith("\n"), check.err)
    var refused = _run(_args("ssh-ca", "sign", "--ca-key-file", "/k"), serve)
    assert_equal(refused.status, 2)
    assert_equal(refused.out, "")
    assert_true(refused.err.startswith("error: the following required arguments were not provided:"), refused.err)
    var ttl = _run(
        _args(
            "ssh-ca",
            "sign",
            "--ca-key-file",
            "/k",
            "--public-key-file",
            "/p",
            "--host-id",
            "h",
            "--operator",
            "o",
            "--ttl-s",
            "59",
        ),
        serve,
    )
    assert_equal(ttl.status, 2)
    assert_true("59 is not in 60..=28800" in ttl.err, ttl.err)
    assert_equal(serve.calls, 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
