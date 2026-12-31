# =============================================================================
# test_main.mojo -- the program forwards to its library: `--version` answers with the program's name and version and exits 0, a
# command line that does not parse exits 2, an `update-hook` step reaches its code with the exit status and the report of the
# contract, and `serve` reads the one thing it takes from the environment, systemd's `NOTIFY_SOCKET`.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/tests/binary.rs (the_binary_forwards_its_arguments_and_exit_status,
# the_binary_refuses_an_unreadable_update_hook_command_line, the_binary_fails_a_step_whose_params_are_missing,
# the_binary_reads_the_notify_socket_for_the_flag).
#
# Where this differs from the Rust: the Rust tests run the built program as a child process, which a test of a Mojo library
# cannot (its programs are separate targets, and a test is hermetic). They call `main_with`, the entry point the program's `main`
# forwards to, over strings for the two streams, the notify socket given as the environment would give it; the one thing a
# child process shows that this does not, that `main_process` hands the process's real streams and `NOTIFY_SOCKET` to
# `main_with`, is the last test of test_cli.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import join

from hostkeeper_pxe.cli import VERSION, main_with
from hostkeeper_pxe.hook_kit import strings
from hostkeeper_pxe.testing import scratch


struct Ended(Copyable, Movable, Writable):
    """What a run of `main_with` ended as."""

    var status: Int
    var out: String
    var err: String

    def __init__(out self, status: Int, out_text: String, err_text: String):
        self.status = status
        self.out = out_text.copy()
        self.err = err_text.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Ended { ", self.status, ", ", self.out, ", ", self.err, " }")


def pxe(args: List[String], socket: Optional[String] = None) -> Ended:
    """The program, with the environment of a user who has no systemd notify socket unless `socket` gives one."""
    var out = String()
    var err = String()
    var status = main_with(args, socket.copy(), out, err)
    return Ended(status, out, err)


def test_the_binary_forwards_its_arguments_and_exit_status() raises:
    """Proves that the program answers `--version` with its name and version and exits 0, and that a `serve` with no flags, the
    verb `fetch` that is gone and a bare step verb each exit 2. Catches a binary that does not forward its arguments, or drops
    the library's exit status."""
    var version = pxe(strings("--version"))
    assert_equal(version.status, 0)
    assert_equal(version.out, String("pxe ", VERSION, "\n"))
    assert_equal(pxe(strings("serve")).status, 2)
    assert_equal(pxe(strings("fetch")).status, 2)
    assert_equal(pxe(strings("uninstall", "--params", "p")).status, 2)


def test_the_binary_refuses_an_unreadable_update_hook_command_line() raises:
    """Proves that, run as the program, an `update-hook` command line the contract cannot read exits 2 with the one line
    `pxe update-hook: <why>` and nothing on standard output. Catches a binary whose hook parse refusal exits 1 or prints a
    report."""
    var ended = pxe(strings("update-hook", "prepare"))
    assert_equal(ended.status, 2)
    assert_equal(ended.out, "")
    assert_equal(ended.err, "pxe update-hook: prepare needs the staged release directory\n")


def test_the_binary_fails_a_step_whose_params_are_missing() raises:
    """Proves that, run as the program, a step reaches the hook: a params file that is not there fails the step with exit
    status 1, one line on standard error naming the step and the file, and the report of the contract as the last line of
    standard output; nothing is made. Catches a binary whose steps never read the updater's params, or print the report
    elsewhere."""
    var missing = join(scratch("main-missing"), "pxe-binary-scratch-missing.toml")
    var ended = pxe(strings("update-hook", "uninstall", "--params", missing))
    assert_equal(ended.status, 1)
    assert_true(ended.err.startswith(String("pxe uninstall: ", missing, ": ")), ended.err)
    assert_equal(ended.err.count("\n"), 1, ended.err)
    assert_equal(ended.out.count("\n"), 1, ended.out)
    assert_true('"class":"environment"' in ended.out, ended.out)
    assert_true('"reason":"bad_params"' in ended.out, ended.out)


def _serve(config: String, notify: Bool, socket: Optional[String]) raises -> String:
    """The error line of a `serve` whose daemon config is not there, as run with `--notify-systemd` or not and with the
    notify socket `socket` or none."""
    var args = strings(
        "serve", "--mode", "router", "--address", "192.0.2.10", "--coordinator", "https://192.0.2.1:8444", "--ca-file", "ca",
        "--token-file", "token", "--dir", "d", "--ssh-authorized-keys", "keys", "--user-id", "65534", "--group-id", "65534",
        "--daemon-config", config,
    )
    if notify:
        args.append("--notify-systemd")
    var ended = pxe(args, socket)
    assert_equal(ended.status, 1, String(ended))
    return ended.err


def test_the_binary_reads_the_notify_socket_for_the_flag() raises:
    """Proves that `serve --notify-systemd` takes the notify socket from the environment systemd sets: with none, the start is
    refused naming it; with one, the start goes on to read its daemon config, which is not there, and the line is about that
    file instead; and without the flag the socket is not used. Catches a binary that never reads `NOTIFY_SOCKET`, or reads it
    when the flag is not given."""
    var config = join(scratch("main-notify"), "pxe-binary-scratch-daemon.toml")
    assert_equal(
        _serve(config, True, None),
        "pxe serve: --notify-systemd was given, but systemd set no notify socket (NOTIFY_SOCKET)\n",
    )
    var with_socket = _serve(config, True, Optional[String]("/run/none"))
    assert_true(with_socket.startswith(String("pxe serve: ", config, ": ")), with_socket)
    var no_flag = _serve(config, False, Optional[String]("/run/none"))
    assert_true(no_flag.startswith(String("pxe serve: ", config, ": ")), no_flag)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
