# =============================================================================
# test_flags_file.mojo -- `serve --config <file>`: what the file's keys and values stand for, where they are put, and every way a
# file or the flag is refused, each by its full message.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/config_file_tests.rs, each under its Rust name where it applies:
# - each_kind_of_value_stands_for_its_flag_in_the_order_of_the_keys
# - the_flags_of_the_file_stand_where_the_flag_stood
# - arguments_without_the_flag_or_of_another_verb_are_given_back_unchanged
# - the_packaged_file_parses_as_the_command_line_it_stands_for
# - a_flag_the_file_gives_and_the_command_line_gives_again_is_refused_by_the_parser
# - a_key_that_is_no_flag_of_serve_is_refused_by_the_parser
# - every_value_that_is_no_flag_is_refused_naming_its_key
# - an_unreadable_or_invalid_file_and_a_second_flag_are_refused_by_their_full_message
# - the_file_is_read_when_it_is_a_regular_file_of_at_most_the_limit
# - the_file_turns_the_wildcard_private_listener_on_with_true_only
# - the_file_key_macos_update_via_takes_daemon_and_refuses_apple_business
# - a_flag_name_is_lower_case_letters_digits_and_dashes_from_a_letter
# Not ported: the_packaged_template_parses_as_the_flags_of_serve_the_unit_starts_with (the template is the Rust release's and names the
# file store), and the_binary_exits_2_on_a_file_that_holds_no_flags_and_names_it, which test_cli.mojo holds through `main_with`.
# Differences from the Rust: the package's file holds the flags of the database store (`database-dsn-file`, `halt-marker-file`) where
# the Rust's holds `state-file`, which this build does not serve; the refusals of the parser are held by their kind and text.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from cli_flags import CliError, CliErrorKind
from libc.at_calls import OpenFlags, at_cwd, mkdirat, openat
from libc.fd_write_all import write_all_fd
from runtime_paths import test_tmpdir

from hostkeeper_coordinator.flags import program
from hostkeeper_coordinator.flags_file import (
    FlagsFileError,
    FlagsWhy,
    MAX_BYTES,
    RealFlagsFile,
    ReadFlagsFile,
    expand,
    flags_from_toml,
    is_flag_name,
)
from hostkeeper_coordinator.flags_serve import ServeFlags

comptime PACKAGED = """
heartbeat-listen = "192.0.2.10:8443"
private-listen = "192.0.2.10:8444"
tls-cert = "/etc/hostkeeper-coordinator/tls.pem"
tls-key = "/etc/hostkeeper-coordinator/tls.key"
client-ca = "/etc/hostkeeper-coordinator/client-ca.pem"
oidc-config = "/etc/hostkeeper-coordinator/oidc.toml"
tokens-file = "/etc/hostkeeper-coordinator/tokens.toml"
database-dsn-file = "/etc/hostkeeper-coordinator/database.dsn"
halt-marker-file = "/var/lib/hostkeeper-coordinator/halt.marker"
live-rollouts = 2
server-name = ["coordinator.example.com", "192.0.2.10"]
ca-key-file = "/var/lib/hostkeeper-coordinator/ca.key"
server-cert-file = "/var/lib/hostkeeper-coordinator/server.pem"
ca-init = false
"""

comptime NOT_A_FLAG = " is not the name of a flag: lower-case letters, digits and '-', starting with a letter"
comptime NOT_A_VALUE = ", not a string, an integer, a boolean or an array of strings or integers"


struct FixedFile(Copyable, Movable, ReadFlagsFile):
    """A reader that hands back `text` for the path `want` and fails for any other."""

    var want: String
    var text: String

    def __init__(out self, want: String, text: String):
        self.want = want.copy()
        self.text = text.copy()

    def read(self, path: String) raises -> String:
        if path == self.want:
            return self.text.copy()
        raise Error("No such file")


struct NoFile(Copyable, Movable, ReadFlagsFile):
    """A reader that must not be asked: any read fails the test."""

    def __init__(out self):
        pass

    def read(self, path: String) raises -> String:
        raise Error("a file was read: " + path)


def _args(*words: String) -> List[String]:
    var out = List[String]()
    for word in words:
        out.append(word.copy())
    return out^


def _scratch(name: String) raises -> String:
    var dir = test_tmpdir() + "/coordinator_flags_file_" + name
    _ = mkdirat(at_cwd(), dir, 0o700)
    return dir^


def _write(path: String, text: String) raises:
    var fd = openat(at_cwd(), path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, 0o600)
    var bytes = List[UInt8](text.as_bytes())
    _ = write_all_fd(fd.raw(), Span(bytes), "write " + path)
    _ = fd^


def _why(text: String) raises -> String:
    """Why the TOML `text` holds no flags."""
    try:
        _ = flags_from_toml(text)
    except e:
        return String(e)
    return String("taken")


def _expanded(args: List[String], text: String) raises -> List[String]:
    return expand(args, FixedFile("/f", text))


def _refused_expand(args: List[String], text: String) raises -> FlagsFileError:
    try:
        _ = expand(args, FixedFile("/f", text))
    except e:
        return e^
    raise Error("the flags were expanded")


def _parse(args: List[String]) raises CliError -> ServeFlags:
    """The flags of `args`, which begin with `serve`."""
    var parsed = program().parse(args)
    return ServeFlags.from_parsed(parsed.subcommand())


def _parser_refusal(args: List[String]) raises -> CliError:
    try:
        _ = program().parse(args)
    except e:
        return e^
    raise Error("the command line was taken")


def _equal(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


# Proves: a string or an integer is the flag's value, `true` a flag with no value, `false` leaves the flag out, an array gives the flag
# once per element, and the keys are taken in byte order, whatever order the file has them. Catches: a key read in the file's order, a
# boolean `false` that turns a flag on, and an array that gives the flag once.
def test_each_kind_of_value_stands_for_its_flag_in_the_order_of_the_keys() raises:
    var text = 'zeta = "z"\nalpha = 7\non = true\noff = false\nmany = ["a", 2]\n'
    _equal(
        flags_from_toml(text), _args("--alpha", "7", "--many", "a", "--many", "2", "--on", "--zeta", "z")
    )
    assert_equal(len(flags_from_toml("")), 0)


# Proves: `--config <file>` and `--config=<file>` after `serve` are replaced where they stand by the flags of the file, the arguments
# before and after kept in order. Catches: the file's flags put at the end or the start, or the flag's value left behind.
def test_the_flags_of_the_file_stand_where_the_flag_stood() raises:
    var spread = _expanded(
        _args("serve", "--quiet-secs", "5", "--config", "/f", "--ui-dir", "/u"), 'health-listen = "127.0.0.1:9"'
    )
    _equal(spread, _args("serve", "--quiet-secs", "5", "--health-listen", "127.0.0.1:9", "--ui-dir", "/u"))
    var joined = _expanded(_args("serve", "--config=/f"), "ca-init = true")
    _equal(joined, _args("serve", "--ca-init"))


# Proves: arguments of another verb, arguments with no `--config`, a flag that only starts like it, and a `--config` last with no value
# are given back unchanged, and no file is read for them. Catches: a file read for a verb that is not `serve`, or for a flag named
# `--configs`.
def test_arguments_without_the_flag_or_of_another_verb_are_given_back_unchanged() raises:
    var cases = List[List[String]]()
    cases.append(_args())
    cases.append(_args("backup", "--config", "/f"))
    cases.append(_args("serve", "--ui-dir", "/u"))
    cases.append(_args("serve", "--configs", "/f", "--config-x=1"))
    cases.append(_args("serve", "--config"))
    for i in range(len(cases)):
        _equal(expand(cases[i], NoFile()), cases[i])


# Proves: the file of the package's unit stands for a command line that parses, with the values it gives. Catches: a file whose keys
# the parser does not take.
def test_the_packaged_file_parses_as_the_command_line_it_stands_for() raises:
    var expanded = _expanded(_args("serve", "--config", "/f"), String(PACKAGED))
    var flags = _parse(expanded)
    assert_equal(flags.heartbeat_listen, "192.0.2.10:8443")
    assert_equal(flags.private_listen, "192.0.2.10:8444")
    assert_equal(len(flags.server_names), 2)
    assert_equal(flags.server_names[0], "coordinator.example.com")
    assert_equal(flags.server_names[1], "192.0.2.10")
    assert_false(flags.ca_init)
    assert_false(Bool(flags.config))
    assert_equal(flags.database_dsn_file, "/etc/hostkeeper-coordinator/database.dsn")
    assert_equal(flags.live_rollouts, 2)


# Proves: a flag the file gives and the command line gives again is refused by the parser as a flag given twice. Catches: the command
# line's value silently replacing the file's.
def test_a_flag_the_file_gives_and_the_command_line_gives_again_is_refused_by_the_parser() raises:
    var expanded = _expanded(_args("serve", "--heartbeat-listen", "192.0.2.1:1", "--config", "/f"), String(PACKAGED))
    var refused = _parser_refusal(expanded)
    assert_true(refused.kind == CliErrorKind.GIVEN_TWICE)
    assert_equal(refused.exit_status, 2)
    assert_true(refused.text.startswith("error: the argument '--heartbeat-listen <HEARTBEAT_LISTEN>' cannot be used multiple times"))


# Proves: a key that is a well-formed name but no flag of `serve` is refused by the parser as an unknown argument. Catches: an unknown
# key passed over.
def test_a_key_that_is_no_flag_of_serve_is_refused_by_the_parser() raises:
    var expanded = _expanded(_args("serve", "--config", "/f"), String(PACKAGED) + 'no-such-flag = "x"\n')
    var refused = _parser_refusal(expanded)
    assert_true(refused.kind == CliErrorKind.UNKNOWN_ARGUMENT)
    assert_equal(refused.argument, "--no-such-flag")
    assert_equal(refused.exit_status, 2)


# Proves: every value that is no flag is refused naming its key, each by its full text: a float, a date, a table, an empty array, an
# array of another kind, the key `config`, and a key that is no flag name; a text that is no TOML is refused `not TOML: ...`. Catches:
# a value passed over or named wrongly.
def test_every_value_that_is_no_flag_is_refused_naming_its_key() raises:
    assert_equal(_why("a = 1.5"), String("a: a float", NOT_A_VALUE))
    assert_equal(_why("a = 2026-09-27"), String("a: a datetime", NOT_A_VALUE))
    assert_equal(_why("a = 2026-09-27T08:00:00Z"), String("a: a datetime", NOT_A_VALUE))
    assert_equal(_why("[a]\nb = 1"), String("a: a table", NOT_A_VALUE))
    assert_equal(_why("a = []"), "a: an empty array gives no flag; leave the key out")
    assert_equal(_why('a = ["x", true]'), "a: each element must be a string or an integer")
    assert_equal(_why('a = [["x"]]'), "a: each element must be a string or an integer")
    assert_equal(_why('config = "/other"'), "config: the file cannot name another file of flags")
    assert_equal(_why('Upper = "x"'), String('"Upper"', NOT_A_FLAG))
    assert_equal(_why('"-dash" = "x"'), String('"-dash"', NOT_A_FLAG))
    assert_equal(_why('"a_b" = "x"'), String('"a_b"', NOT_A_FLAG))
    assert_equal(_why('"" = "x"'), String('""', NOT_A_FLAG))
    var not_toml = _why("a = ")
    assert_true(not_toml.startswith("not TOML: "), not_toml)


# Proves: a file that cannot be read, a file that holds no flags and a second `--config` are refused by their full messages, with the
# kind and the path. Catches: a message that leaves out the flag, the path or the reason.
def test_an_unreadable_or_invalid_file_and_a_second_flag_are_refused_by_their_full_message() raises:
    var unreadable = _refused_expand(_args("serve", "--config", "/missing"), "")
    assert_equal(unreadable.text, "--config /missing: No such file")
    assert_equal(unreadable.kind, FlagsFileError.UNREADABLE)
    assert_equal(unreadable.path, "/missing")

    var invalid = _refused_expand(_args("serve", "--config=/f"), "a = []")
    assert_equal(invalid.kind, FlagsFileError.INVALID)
    assert_equal(invalid.path, "/f")
    assert_equal(invalid.why, "a: an empty array gives no flag; leave the key out")
    assert_equal(invalid.text, "--config /f: a: an empty array gives no flag; leave the key out")

    var twice = _args("serve", "--config", "/f", "--config=/g")
    var refused = FlagsFileError(FlagsFileError.INVALID, String(), String())
    try:
        _ = expand(twice, NoFile())
    except e:
        refused = e^
    assert_equal(refused.kind, FlagsFileError.TWICE)
    assert_equal(refused.text, "--config is given twice: the flags of serve come from one file")


# Proves: the real reader takes a regular file of at most 65536 bytes, and refuses one of 65537 bytes, a directory and a file that is
# not there, each by its text. Catches: a limit off by one, a directory read as a file, and a missing file named otherwise.
def test_the_file_is_read_when_it_is_a_regular_file_of_at_most_the_limit() raises:
    var dir = _scratch("read")
    var file = dir + "/serve.toml"
    var reader = RealFlagsFile()
    _write(file, "ca-init = true\n")
    assert_equal(reader.read(file), "ca-init = true\n")

    _write(file, String("#") * MAX_BYTES)
    assert_equal(reader.read(file).byte_length(), MAX_BYTES)

    _write(file, String("#") * (MAX_BYTES + 1))
    var too_large = String()
    try:
        _ = reader.read(file)
    except e:
        too_large = String(e)
    assert_equal(too_large, "65537 bytes, more than the 65536 a file of flags may hold")

    var directory = String()
    try:
        _ = reader.read(dir)
    except e:
        directory = String(e)
    assert_equal(directory, "not a regular file")

    var missing = String()
    try:
        _ = reader.read(dir + "/absent")
    except e:
        missing = String(e)
    assert_equal(missing, "No such file or directory (os error 2)")


def _wildcard(value: String) raises -> ServeFlags:
    var text = String(PACKAGED)
    text = text.replace('private-listen = "192.0.2.10:8444"', 'private-listen = "0.0.0.0:8444"')
    text += String("private-listen-wildcard = ", value, "\n")
    return _parse(_expanded(_args("serve", "--config", "/f"), text))


# Proves: the file turns the opt-in for a wildcard private listener on with `private-listen-wildcard = true` and leaves it off with
# `false`, as the flag given or not. Catches: a `false` read as the flag being given.
def test_the_file_turns_the_wildcard_private_listener_on_with_true_only() raises:
    var on = _wildcard("true")
    assert_equal(on.private_listen, "0.0.0.0:8444")
    assert_true(on.private_listen_wildcard)
    var off = _wildcard("false")
    assert_equal(off.private_listen, "0.0.0.0:8444")
    assert_false(off.private_listen_wildcard)


# Proves: `macos-update-via = "daemon"` in the file stands for `--macos-update-via daemon`, while `"apple-business"` is refused as a
# value of a flag the parser knows, in the flag's own words. Catches: a refusal that names an unknown flag instead of the value.
def test_the_file_key_macos_update_via_takes_daemon_and_refuses_apple_business() raises:
    var args = _args("serve", "--config", "/f")
    var daemon = _parse(_expanded(args, String(PACKAGED) + 'macos-update-via = "daemon"\n'))
    assert_equal(daemon.macos_update_via, "daemon")
    var refused = CliError(CliErrorKind.MISUSE, String(), String(), 1)
    var business = _expanded(args, String(PACKAGED) + 'macos-update-via = "apple-business"\n')
    try:
        _ = _parse(business)
    except e:
        refused = e^
    assert_true(refused.kind == CliErrorKind.INVALID_VALUE)
    assert_equal(
        refused.text,
        (
            "error: invalid value 'apple-business' for '--macos-update-via <WAY>': apple-business is not built: Apple Business offers"
            " no call that installs an update on one Mac; only daemon is taken\n\nFor more information, try '--help'.\n"
        ),
    )


# Proves: a flag name is lower-case letters, digits and `-`, starting with a lower-case letter, and each other character or an empty
# name is not one. Catches: a name with a digit or a dash in it refused, or a name with another character taken.
def test_a_flag_name_is_lower_case_letters_digits_and_dashes_from_a_letter() raises:
    for name in ["a", "a1", "a-1", "abc-def2", "tls-reload-secs"]:
        assert_true(is_flag_name(name), name)
    for name in ["", "1a", "-a", "A", "aB", "a_b", "a.b", "a b", "éa"]:
        assert_false(is_flag_name(name), name)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
