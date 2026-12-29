# =============================================================================
# test_cli.mojo -- the command line of `pxe`: what parses, the exit status and the one line of each outcome, `--help` and
# `--version`, the flags of `serve`, a unit's `serve` line read with the program's parser, and the release URL.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/cli_tests.rs (a_command_line_that_does_not_parse_exits_2,
# an_update_hook_command_line_that_cannot_be_read_exits_2, help_and_version_go_to_standard_output, the_program_runs_the_verb,
# serve_takes_its_flags_and_reports_its_refusal, a_serve_line_is_read_with_the_programs_parser,
# the_release_url_is_https_without_query_or_fragment), and Mojo-only tests of the verbs' own help and of the entry point that
# takes the process's standard streams. The tests of the settings file, of the steps and of `seed-image` through the command
# line are in test_cli_settings.mojo, test_cli_hook.mojo and test_seed_image.mojo.
#
# Where this differs from the Rust: komira's usage line always has `[OPTIONS]` (`Usage: pxe [OPTIONS] <COMMAND>`, where clap's
# for a command with no option of its own is `Usage: pxe <COMMAND>`), so the first case of
# a_command_line_that_does_not_parse_exits_2 looks for that; `the_program_runs_the_verb` calls `main_with` and the exit status is an `Int`; a serve that
# must not be reached refuses with `serve is not reached`; the arguments do not hold the program's name; the version is
# `cli.VERSION`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_pxe_packets.dhcp import Mode

from hostkeeper_pxe.cli import ServeLine, VERSION, main_with, main_process, parse_serve_line, systemd_notify_socket
from hostkeeper_pxe.cli_kit import Recording, host_of, run_step, run_with
from hostkeeper_pxe.hook_flags import release_url
from hostkeeper_pxe.hook_kit import Setup, exists, strings


def _no_codes() -> List[Int]:
    return List[Int]()


def _refused(args: List[String], text: String) raises:
    """Asserts that `args` exit 2 with `text` on standard error and nothing on standard output."""
    var ran = run_step(args, 0, _no_codes())
    assert_equal(ran.status, 2, String(" ").join(args))
    assert_equal(ran.out.byte_length(), 0, String(" ").join(args))
    assert_true(text in ran.err, String(String(" ").join(args), ": ", ran.err))


def test_a_command_line_that_does_not_parse_exits_2() raises:
    """Proves that a command line that does not parse exits 2 and says why on standard error: no verb, the verb `fetch` that is
    gone, the bare step verbs that are gone (a step is `update-hook <step>`), a mode that is not one; nothing is reached.
    Catches the old `fetch` verb or a bare step verb still answering."""
    _refused(strings(), "Usage: pxe [OPTIONS] <COMMAND>")
    _refused(strings("fetch", "--release", "https://r.example"), "unrecognized subcommand 'fetch'")
    _refused(strings("prepare", "/staged", "--params", "p"), "unrecognized subcommand 'prepare'")
    _refused(strings("uninstall", "--params", "p"), "unrecognized subcommand 'uninstall'")
    _refused(strings("serve", "--mode", "both"), "invalid value 'both' for '--mode <MODE>'")


def _unreadable(args: List[String], line: String) raises:
    """Asserts that the hook's command line `args` exit 2 with exactly `line` on standard error."""
    var ran = run_step(args, 0, _no_codes())
    assert_equal(ran.status, 2, String(" ").join(args))
    assert_equal(ran.out, "", String(" ").join(args))
    assert_equal(ran.err, line, String(" ").join(args))


def test_an_update_hook_command_line_that_cannot_be_read_exits_2() raises:
    """Proves that an `update-hook` command line the hook contract cannot read exits 2 with the one line
    `pxe update-hook: <why>` on standard error and nothing on standard output, and that no step runs. Catches a step run
    without its params file, a prepare without its staged release, and a parse refusal that exits 1 or prints the contract's
    report."""
    _unreadable(strings("update-hook"), "pxe update-hook: no step given\n")
    _unreadable(strings("update-hook", "fetch", "--params", "p"), 'pxe update-hook: unknown step "fetch"\n')
    _unreadable(
        strings("update-hook", "prepare", "--params", "p"), "pxe update-hook: prepare needs the staged release directory\n"
    )
    _unreadable(strings("update-hook", "cutover"), "pxe update-hook: the step needs --params <file>\n")
    _unreadable(strings("update-hook", "verify", "--params"), "pxe update-hook: --params needs a file\n")
    _unreadable(
        strings("update-hook", "verify", "--params", "p", "--params", "q"), "pxe update-hook: --params given twice\n"
    )
    _unreadable(
        strings("update-hook", "verify", "--mode", "proxy", "--params", "p"),
        'pxe update-hook: unexpected argument "--mode"\n',
    )


def test_help_and_version_go_to_standard_output() raises:
    """Proves that `--help` and `--version` go to standard output and exit 0, that the help names every verb and not `fetch`,
    and that the version is `pxe <version>`. Catches help printed as an error and a program that still calls itself
    hostkeeper-pxe."""
    var help = run_step(strings("--help"), 0, _no_codes())
    assert_equal(help.status, 0)
    assert_equal(help.err, "")
    for verb in ["serve", "seed-image", "update-hook"]:
        assert_true(String("  ", verb, " ") in help.out, String(verb, ": ", help.out))
    assert_false("fetch" in help.out, help.out)
    var version = run_step(strings("--version"), 0, _no_codes())
    assert_equal(version.status, 0)
    assert_equal(version.out, String("pxe ", VERSION, "\n"))
    assert_equal(version.err, "")


def test_the_program_runs_the_verb() raises:
    """Proves that the program itself runs a step with root as the owner it trusts and `/usr/bin/systemctl`: a params file
    that is not there is refused before anything is touched. Catches a `main` that returns success without running the step."""
    var setup = Setup.new("main")
    var missing = setup.path("missing.toml")
    var out = String()
    var err = String()
    var code = main_with(strings("update-hook", "uninstall", "--params", missing), None, out, err)
    assert_equal(code, 1)
    assert_false(exists(setup.boot))
    assert_true(err.startswith(String("pxe uninstall: ", missing, ": ")), err)


def test_serve_takes_its_flags_and_reports_its_refusal() raises:
    """Proves that `serve --help` lists every flag of `serve`; that `serve` without `--mode` exits 2 naming it, and the serve
    is not reached; that a refused serve prints one line, `pxe serve: <why>`, and exits 1; and that a serve that stops prints
    nothing and exits 0. Catches a serve that starts in a mode the operator did not name, and a refusal that exits 0."""
    var help = run_step(strings("serve", "--help"), 0, _no_codes())
    assert_equal(help.status, 0)
    for flag in [
        "--mode",
        "--address",
        "--interface",
        "--dhcp-listen",
        "--proxy-listen",
        "--tftp-listen",
        "--http-listen",
        "--dhcp-reply-to",
        "--coordinator",
        "--ca-file",
        "--token-file",
        "--dir",
        "--daemon-config",
        "--ssh-authorized-keys",
        "--install-disk",
        "--serial-console",
        "--extra-partition",
        "--kernel-parameter",
        "--repositories",
        "--reinstall",
        "--user-id",
        "--group-id",
        "--tftp-timeout-ms",
        "--settings",
        "--notify-systemd",
    ]:
        assert_true(flag in help.out, String(flag, ": ", help.out))
    var required = strings(
        "serve", "--address", "192.0.2.10", "--coordinator", "https://192.0.2.1:8444", "--ca-file", "ca.pem",
        "--token-file", "token", "--dir", "boot", "--daemon-config", "c.toml", "--ssh-authorized-keys", "keys",
        "--user-id", "1000", "--group-id", "1000",
    )
    var without = run_step(required, 0, _no_codes())
    assert_equal(without.status, 2)
    assert_equal(without.out, "")
    assert_true("--mode <MODE>" in without.err, without.err)
    var with_mode = required.copy()
    with_mode.append("--mode")
    with_mode.append("router")
    var host = host_of(0)
    var refusing = Recording.refusing("the coordinator could not be read")
    var refused = run_with(with_mode, refusing, host)
    assert_equal(refused.status, 1)
    assert_equal(refused.out, "")
    assert_equal(refused.err, "pxe serve: the coordinator could not be read\n")
    assert_equal(refusing.calls(), 1)
    var flags = refusing.flags(0)
    assert_true(flags.mode == Mode.ROUTER)
    assert_false(flags.notify_systemd)
    assert_false(Bool(flags.settings))
    assert_false(Bool(flags.repositories))
    var stopping = Recording()
    var stopped = run_with(with_mode, stopping, host)
    assert_equal(stopped.status, 0)
    assert_equal(stopped.out, "")
    assert_equal(stopped.err, "")


def _all_from_settings() -> List[String]:
    return strings(
        "--mode", "router", "--address", "192.0.2.10", "--coordinator", "https://192.0.2.1:8444", "--ca-file", "ca",
        "--token-file", "token", "--daemon-config", "config", "--ssh-authorized-keys", "keys", "--user-id", "1",
        "--group-id", "1",
    )


def _why(args: List[String], settings: List[String]) raises -> String:
    try:
        _ = parse_serve_line(args, settings)
    except e:
        return String(e)
    raise Error("the line was read: " + String(" ").join(args))


def test_a_serve_line_is_read_with_the_programs_parser() raises:
    """Proves that `parse_serve_line` reads a `serve` line with the program's parser: the settings file, the directory and
    the readiness flag come back, a line the parser refuses is its refusal on one line, and a line of another verb is not a
    `serve` line. Catches a unit check that accepts a line the program would refuse."""
    var line = parse_serve_line(
        strings("serve", "--notify-systemd", "--settings", "s.toml", "--dir", "d"), _all_from_settings()
    )
    assert_true(line == ServeLine(Optional[String]("s.toml"), "d", True))
    assert_true(line != ServeLine(Optional[String](), "d", True))
    assert_equal(String(line), "ServeLine { d }")
    assert_equal(
        _why(strings("serve", "--dir", "d", "--archive", "x"), _all_from_settings()),
        "unexpected argument '--archive' found",
    )
    assert_equal(
        _why(strings("serve", "--dir", "d"), List[String]()),
        (
            "the following required arguments were not provided: --mode <MODE> --address <ADDRESS> --coordinator <COORDINATOR>"
            " --ca-file <CA_FILE> --token-file <TOKEN_FILE> --daemon-config <DAEMON_CONFIG> --ssh-authorized-keys"
            " <SSH_AUTHORIZED_KEYS> --user-id <USER_ID> --group-id <GROUP_ID>"
        ),
    )
    assert_equal(_why(strings("update-hook", "verify"), List[String]()), "not a serve line")
    assert_equal(
        _why(
            strings("seed-image", "--settings", "s", "--dir", "d", "--host-id", "h-1", "--mac", "52:54:00:00:00:01", "--output", "o"),
            List[String](),
        ),
        "not a serve line",
    )
    var big = _all_from_settings()
    big[len(big) - 3] = "4294967296"
    assert_equal(
        _why(strings("serve", "--dir", "d"), big),
        "invalid value '4294967296' for '--user-id <USER_ID>': number too large to fit in target type",
    )


def test_the_release_url_is_https_without_query_or_fragment() raises:
    """Proves that the release URL of the params is `https://` with no query or fragment. Catches a release URL that could
    carry a query into the downloads."""
    assert_equal(release_url("https://r.example/v1"), "https://r.example/v1")
    for bad in [
        "",
        "https://",
        "http://r.example",
        "https://r.example/v1?x=1",
        "https://r.example/#f",
        "https://r.example/a b",
    ]:
        var refused = String()
        try:
            _ = release_url(bad)
        except e:
            refused = String(e)
        assert_equal(refused, "not an https:// URL without a query or fragment", bad)


def test_each_verb_answers_its_own_help() raises:
    """Proves that `--help` after a verb is the parser's help of that verb, `update-hook`'s included (which otherwise takes
    its arguments raw), and that `help <verb>` is the same. Catches an `update-hook` that takes `--help` as a step word."""
    for verb in ["serve", "seed-image", "update-hook"]:
        var ran = run_step(strings(verb, "--help"), 0, _no_codes())
        assert_equal(ran.status, 0, verb)
        assert_equal(ran.err, "", verb)
        assert_true(String("Usage: pxe ", verb) in ran.out, ran.out)
        var short = run_step(strings(verb, "-h"), 0, _no_codes())
        assert_equal(short.out, ran.out, verb)
    var seed_help = run_step(strings("seed-image", "--help"), 0, _no_codes())
    for flag in ["--settings", "--dir", "--host-id", "--mac", "--platform", "--reinstall", "--output"]:
        assert_true(flag in seed_help.out, String(flag, ": ", seed_help.out))
    var by_word = run_step(strings("help", "serve"), 0, _no_codes())
    assert_equal(by_word.status, 0)
    assert_equal(by_word.out, run_step(strings("serve", "--help"), 0, _no_codes()).out)


def test_the_process_entry_forwards_to_the_library() raises:
    """Proves that `main_process`, which the program's `main` calls, runs the command line over the process's own standard
    streams and returns the library's exit status: 0 for `--version`, 2 for a verb that is gone, and that the notify socket it
    reads is either not set or a text. Catches a program whose exit status is not the library's."""
    assert_equal(main_process(strings("--version")), 0)
    assert_equal(main_process(strings("fetch")), 2)
    var socket = systemd_notify_socket()
    if socket:
        assert_true(socket.value().byte_length() > 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
