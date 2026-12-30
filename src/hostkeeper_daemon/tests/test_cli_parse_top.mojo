# =============================================================================
# test_cli_parse_top.mojo -- the word after `hostkeeper`: help, version, an unknown word, `help <command>`, `renew`, and how a
# usage error is printed.
# =============================================================================
#
# The port of the behaviour of `Cli::try_parse_from` and `Cli::parse_from` of crates/hostkeeper-daemon/src/cli.rs for the lines
# that name no daemon and no hook: the Rust tests cli_ci.rs, cli_ctl.rs and cli_removed_verbs.rs (ported in test_cli_removed.mojo)
# pin the unknown words; the tests of `help`, `--version`, a bare `hostkeeper` and `renew` have no Rust test of their own (clap
# does that work there) and are behaviour tests of the Mojo parser.
#
# Not ported: none.
#
# Deviations from the Rust:
#   * `Cli::parse_from`, which prints and exits, is `usage_exit` (it prints and answers the status), and `parse_or_exit` prints
#     and answers `None`; the streams are two buffers.
#   * The exact texts are clap's with no colour, as `usage_error` renders them.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.cli_help_text import help_of, version_line
from hostkeeper_daemon.cli_parse import TOP_USAGE, Command, command_names, parse, parse_or_exit, usage_exit
from hostkeeper_daemon.defaults import PKI_DIR
from hostkeeper_daemon.local_args import LocalVerb
from hostkeeper_daemon.streams import Streams
from hostkeeper_daemon.testing_cli import line, refused
from hostkeeper_daemon.usage_error import UsageError

comptime HINT = "For more information, try '--help'.\n"
"""The last line of an error that is not help."""


def _words(*items: String) -> List[String]:
    """The items as a list."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _path(*names: String) -> List[String]:
    """The names as a help path."""
    var out = List[String]()
    for name in names:
        out.append(String(name))
    return out^


# Proves the program's commands are listed in the order its help lists them, `help` last. Catches a command dropped from the list
# that `help <command>` checks a word against.
def test_the_commands_are_those_of_the_program_help() raises:
    var names = command_names()
    assert_equal(len(names), 7)
    assert_equal(names[0], "daemon")
    assert_equal(names[1], "maintenance-hook")
    assert_equal(names[2], "activate")
    assert_equal(names[3], "pin")
    assert_equal(names[4], "unpin")
    assert_equal(names[5], "renew")
    assert_equal(names[6], "help")


# Proves a bare `hostkeeper` is the short help of the program as an error: kind DISPLAY_HELP_ON_MISSING, exit status 2, standard
# error; `-h` is the short help and `--help` the long, to standard output with status 0. Catches a bare line run as a command, and
# help written to the error stream.
def test_a_bare_line_and_the_help_flags_give_the_program_help() raises:
    var bare = refused(List[String]())
    assert_equal(bare.kind, UsageError.DISPLAY_HELP_ON_MISSING)
    assert_equal(Int(bare.exit_code()), 2)
    assert_true(bare.use_stderr())
    var top = List[String]()
    assert_equal(String(bare), help_of(top, False))
    var short = refused(_words("-h"))
    assert_equal(short.kind, UsageError.DISPLAY_HELP)
    assert_equal(Int(short.exit_code()), 0)
    assert_false(short.use_stderr())
    assert_equal(String(short), help_of(top, False))
    var long = refused(_words("--help"))
    assert_equal(long.kind, UsageError.DISPLAY_HELP)
    assert_equal(String(long), help_of(top, True))


# Proves `-V` and `--version` are the version line, to standard output with status 0. Catches a version asked for and run as a
# command, or printed to standard error.
def test_the_version_flags_give_the_version_line() raises:
    for flag in _words("-V", "--version"):
        var error = refused(_words(flag))
        assert_equal(error.kind, UsageError.DISPLAY_VERSION, flag)
        assert_equal(Int(error.exit_code()), 0, flag)
        assert_false(error.use_stderr(), flag)
        assert_equal(String(error), version_line(), flag)


# Proves an unknown flag in front of a command is clap's unexpected argument under the program's usage line, and an unknown word is
# its unrecognized subcommand. Catches an unknown flag run as a command, and a word accepted as a command.
def test_an_unknown_flag_or_word_is_refused_under_the_program_usage() raises:
    var flag = refused(_words("-x"))
    assert_equal(flag.kind, UsageError.UNKNOWN_ARGUMENT)
    assert_equal(Int(flag.exit_code()), 2)
    assert_equal(String(flag), "error: unexpected argument '-x' found\n\n" + TOP_USAGE + "\n\n" + HINT)
    var word = refused(_words("bogus", "--help"))
    assert_equal(word.kind, UsageError.INVALID_SUBCOMMAND)
    assert_equal(String(word), "error: unrecognized subcommand 'bogus'\n\n" + TOP_USAGE + "\n\n" + HINT)


# Proves `help` alone and `help help` give the long help of the program, `help <command>` the long help of that command for each of
# the six, and `help <word>` of a word that is no command is clap's unrecognized subcommand; words after the command are ignored.
# Catches `help daemon` answered with the program's help, and `help bogus` accepted.
def test_help_names_the_command_whose_long_help_it_prints() raises:
    var top = List[String]()
    assert_equal(String(refused(_words("help"))), help_of(top, True))
    assert_equal(refused(_words("help")).kind, UsageError.DISPLAY_HELP)
    assert_equal(String(refused(_words("help", "help"))), help_of(top, True))
    for name in _path("daemon", "maintenance-hook", "activate", "pin", "unpin", "renew"):
        var error = refused(_words("help", name))
        assert_equal(error.kind, UsageError.DISPLAY_HELP, name)
        assert_equal(Int(error.exit_code()), 0, name)
        assert_equal(String(error), help_of(_path(name), True), name)
        assert_equal(String(refused(_words(name, "--help"))), help_of(_path(name), True), name)
        assert_equal(String(refused(_words(name, "-h"))), help_of(_path(name), False), name)
    assert_equal(String(refused(_words("help", "renew", "extra"))), help_of(_path("renew"), True))
    var bogus = refused(_words("help", "bogus"))
    assert_equal(bogus.kind, UsageError.INVALID_SUBCOMMAND)
    assert_equal(Int(bogus.exit_code()), 2)
    assert_equal(String(bogus), "error: unrecognized subcommand 'bogus'\n\n" + TOP_USAGE + "\n\n" + HINT)


# Proves `renew` parses to the local verb `renew` with the pki directory it was given, or the daemon's own default. Catches a
# `renew` line read as another verb, and a default that is not the daemon's pki directory.
def test_renew_takes_the_pki_directory_or_its_default() raises:
    var given = parse(line(_words("renew", "--pki-dir", "/scratch/pki")))
    assert_equal(given.command.kind, Command.LOCAL)
    var verb = given.command.local.value().copy()
    assert_equal(verb.kind, LocalVerb.RENEW)
    assert_equal(verb.renew.value().pki_dir, "/scratch/pki")
    assert_false(Bool(verb.activate))
    assert_false(Bool(verb.pin))
    assert_false(Bool(verb.unpin))
    var bare_renew = parse(line(_words("renew")))
    assert_equal(bare_renew.command.local.value().renew.value().pki_dir, String(PKI_DIR))
    var spelled = parse(line(_words("renew", "--pki-dir=/scratch/pki")))
    assert_true(spelled == given)
    var unknown = refused(_words("renew", "--bogus"))
    assert_equal(unknown.kind, UsageError.UNKNOWN_ARGUMENT)
    assert_equal(
        String(unknown),
        "error: unexpected argument '--bogus' found\n\nUsage: hostkeeper renew [OPTIONS]\n\n" + HINT,
    )


# Proves `usage_exit` prints an error that is help or version to standard output and any other to standard error, each whole and
# nowhere else, and answers the status the error asks for. Catches help printed to the error stream, an error printed to standard
# output, and a status that is not the error's.
def test_a_usage_error_is_printed_to_its_stream_with_its_status() raises:
    var streams = Streams.captured()
    var help = refused(_words("--help"))
    assert_equal(Int(usage_exit(help, streams)), 0)
    assert_equal(streams.out.text(), String(help))
    assert_equal(streams.err.text(), "")
    var failed = Streams.captured()
    var error = refused(_words("bogus"))
    assert_equal(Int(usage_exit(error, failed)), 2)
    assert_equal(failed.err.text(), String(error))
    assert_equal(failed.out.text(), "")


# Proves `parse_or_exit` answers the command of a good line and prints nothing, and for a wrong line or one that asks for help
# prints its text to the stream `usage_exit` would and answers `None`. Catches a good line that prints, and a wrong line that is
# answered as a command.
def test_parse_or_exit_answers_a_command_or_prints_and_answers_none() raises:
    var good = Streams.captured()
    var cli = parse_or_exit(line(_words("renew")), good)
    assert_true(Bool(cli))
    assert_equal(cli.value().command.kind, Command.LOCAL)
    assert_equal(good.out.text(), "")
    assert_equal(good.err.text(), "")
    var wrong = Streams.captured()
    assert_false(Bool(parse_or_exit(line(_words("bogus")), wrong)))
    assert_equal(wrong.out.text(), "")
    assert_equal(
        wrong.err.text(), "error: unrecognized subcommand 'bogus'\n\n" + TOP_USAGE + "\n\n" + HINT
    )
    var asked = Streams.captured()
    assert_false(Bool(parse_or_exit(line(_words("--version")), asked)))
    assert_equal(asked.out.text(), version_line())
    assert_equal(asked.err.text(), "")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
