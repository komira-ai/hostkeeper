# =============================================================================
# test_cli.mojo -- the command line: the verbs and what each refuses.
# =============================================================================
#
# The routing of `hostkeeper-coordinator-update` (cli.mojo): the update with no
# verb word, `db-backup` with the dump command after `--`, `--version` and
# `--help`, the command lines that are refused with exit status 2 and clap's
# text, and `main_with`, which runs a verb on the machine's ports (only what
# needs no network: a dump by absolute path, and a CA bundle that is not
# there). The validators of the flags are held by test_flags.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from cli_flags import CliError, CliErrorKind
from runtime_paths import test_tmpdir

from hostkeeper_coordinator_update._posix import chmod_path
from hostkeeper_coordinator_update.cli import (
    CallKind,
    VERSION,
    container_name_refusal,
    https_url_refusal,
    main_with,
    parse,
    platform_refusal,
)
from hostkeeper_coordinator_update.files import join, list_names, make_dirs, read_text, write_file


def _error_of(args: List[String]) raises -> CliError:
    """The error `parse` raises for `args`."""
    try:
        _ = parse(args)
    except e:
        return e^
    raise Error("the command line was taken")


def _scratch(name: String) raises -> String:
    var dir = join(test_tmpdir(), "cli_" + name)
    make_dirs(dir, "make " + dir)
    return dir^


def _has(text: String, part: String) -> Bool:
    return text.find(part).or_else(-1) >= 0


def _required_text() -> String:
    """clap's refusal of an update that was given none of its three required
    flags."""
    return (
        String("error: the following required arguments were not provided:\n")
        + "  --download-dir <DOWNLOAD_DIR>\n"
        + "  --coordinator-url <COORDINATOR_URL>\n"
        + "  --ca-file <CA_FILE>\n"
        + "\n"
        + "Usage: hostkeeper-coordinator-update [OPTIONS] --download-dir <DOWNLOAD_DIR> --coordinator-url"
        + " <COORDINATOR_URL> --ca-file <CA_FILE>\n"
        + "\n"
        + "For more information, try '--help'.\n"
    )


# Proves: a command line with no verb word is the update, with the flags it
# names. Catches: a routing that takes the update's flags for another verb.
def test_flags_without_a_verb_are_the_update() raises:
    var call = parse(["--download-dir", "/d", "--coordinator-url", "https://c.example.com", "--ca-file", "/c"])
    assert_true(call.kind == CallKind.UPDATE)
    assert_equal(call.flags.download_dir, "/d")
    assert_equal(call.flags.ca_file, "/c")
    assert_equal(len(call.command), 0)


# Proves: after `db-backup`, `--into` and `--keep` are read and everything
# after the first `--` is the dump command, its own dashes and a second `--`
# included, untouched. Catches: a command whose flags are read as the
# program's, one that loses its first word or its `--`.
def test_db_backup_takes_the_command_after_the_double_dash() raises:
    var call = parse(
        [
            "db-backup",
            "--into",
            "/var/backups",
            "--keep=3",
            "--",
            "docker",
            "compose",
            "exec",
            "-T",
            "postgres",
            "pg_dump",
            "--format=custom",
            "--",
            "--version",
        ]
    )
    assert_true(call.kind == CallKind.DB_BACKUP)
    assert_equal(call.into, "/var/backups")
    assert_equal(call.keep, 3)
    var expected: List[String] = [
        "docker",
        "compose",
        "exec",
        "-T",
        "postgres",
        "pg_dump",
        "--format=custom",
        "--",
        "--version",
    ]
    assert_equal(len(call.command), len(expected))
    for i in range(len(expected)):
        assert_equal(call.command[i], expected[i])


# Proves: the update's flags may come before the verb word, and a flag's value
# that is spelled `db-backup` is a value, not the verb. Catches: a router that
# takes the first `db-backup` it sees for the verb.
def test_a_flag_value_spelled_like_the_verb_is_not_the_verb() raises:
    var call = parse(
        ["--container", "db-backup", "--download-dir", "/d", "--coordinator-url", "https://c.example.com", "--ca-file", "/c"]
    )
    assert_true(call.kind == CallKind.UPDATE)
    assert_equal(call.flags.container, "db-backup")
    var verb = parse(["--stop-timeout-secs", "9", "db-backup", "--into=/d", "--keep", "1", "--", "x"])
    assert_true(verb.kind == CallKind.DB_BACKUP)
    assert_equal(len(verb.command), 1)


# Proves: `db-backup` with no command, or with `--` and nothing after it, is
# refused with clap's required-argument text and exit status 2. Catches: a
# dump of nothing, or an exit status other than 2.
def test_db_backup_without_a_command_is_refused() raises:
    var text = String(
        "error: the following required arguments were not provided:\n  <COMMAND>...\n\n"
        "Usage: hostkeeper-coordinator-update db-backup --into <INTO> --keep <KEEP> -- <COMMAND>...\n\n"
        "For more information, try '--help'.\n"
    )
    var none = _error_of(["db-backup", "--into", "/d", "--keep", "2"])
    assert_true(none.kind == CliErrorKind.MISSING_REQUIRED)
    assert_equal(none.exit_status, 2)
    assert_equal(none.text, text)
    var bare = _error_of(["db-backup", "--into", "/d", "--keep", "2", "--"])
    assert_equal(bare.exit_status, 2)
    assert_equal(bare.text, text)


# Proves: `--keep 0`, a `--keep` past 4294967295, and a `db-backup` without
# `--into` or `--keep` are refused with exit status 2. Catches: a backup that
# keeps no dump, a count that wraps, a required flag that became optional.
def test_db_backup_refuses_a_bad_keep_and_missing_flags() raises:
    var zero = _error_of(["db-backup", "--into", "/d", "--keep", "0", "--", "x"])
    assert_equal(zero.exit_status, 2)
    assert_true(_has(zero.text, "invalid value '0' for '--keep <KEEP>': 0 is not in 1..=4294967295"))
    var big = _error_of(["db-backup", "--into", "/d", "--keep", "4294967296", "--", "x"])
    assert_true(_has(big.text, "4294967296 is not in 1..=4294967295"))
    var no_keep = _error_of(["db-backup", "--into", "/d", "--", "x"])
    assert_equal(no_keep.exit_status, 2)
    assert_true(_has(no_keep.text, "--keep <KEEP>"))
    var no_into = _error_of(["db-backup", "--keep", "1", "--", "x"])
    assert_true(_has(no_into.text, "--into <INTO>"))
    assert_true(parse(["db-backup", "--into", "/d", "--keep", "4294967295", "--", "x"]).keep == UInt32(4294967295))


# Proves: `--version` prints the program's name and version for standard
# output with exit status 0, as `-V` does. Catches: a version printed as an
# error.
def test_version_is_the_programs_name_and_version() raises:
    var e = _error_of(["--version"])
    assert_true(e.kind == CliErrorKind.VERSION)
    assert_equal(e.exit_status, 0)
    assert_equal(e.text, String("hostkeeper-coordinator-update ") + VERSION + "\n")
    assert_equal(VERSION, "0.1.0")
    var short = _error_of(["-V"])
    assert_equal(short.text, e.text)


# Proves: `--help` is for standard output with exit status 0 and lists the
# update's flags and the verb. Catches: help as an error, a flag or the verb
# missing from it.
def test_help_lists_the_flags_and_the_verb() raises:
    var e = _error_of(["--help"])
    assert_true(e.kind == CliErrorKind.HELP)
    assert_equal(e.exit_status, 0)
    assert_true(_has(e.text, "--download-dir"))
    assert_true(_has(e.text, "--ready-checks"))
    assert_true(_has(e.text, "db-backup"))


# Proves: an unknown flag, an unknown verb and a bare word are refused with
# exit status 2 and clap's text. Catches: an unknown flag that is ignored.
def test_unknown_arguments_are_refused_with_status_two() raises:
    var flag = _error_of(["--bogus"])
    assert_true(flag.kind == CliErrorKind.UNKNOWN_ARGUMENT)
    assert_equal(flag.exit_status, 2)
    assert_true(flag.text.startswith("error: unexpected argument '--bogus' found"))
    var verb = _error_of(["restore"])
    assert_equal(verb.exit_status, 2)
    var after = _error_of(["db-backup", "--into", "/d", "--keep", "1", "--bogus", "--", "x"])
    assert_equal(after.exit_status, 2)
    assert_true(_has(after.text, "'--bogus'"))


# Proves: an update missing its three required flags is refused with clap's
# text naming each, in order, and with only the missing ones listed when some
# are given; exit status 2. Catches: an update that runs with an empty
# download directory, URL or CA file.
def test_the_update_requires_its_three_flags() raises:
    var none = _error_of(List[String]())
    assert_true(none.kind == CliErrorKind.MISSING_REQUIRED)
    assert_equal(none.exit_status, 2)
    assert_equal(none.text, _required_text())
    var some = _error_of(["--download-dir", "/d", "--ca-file", "/c"])
    assert_true(_has(some.text, "provided:\n  --coordinator-url <COORDINATOR_URL>\n\nUsage:"))
    assert_false(_has(some.text, "provided:\n  --download-dir"))


# Proves: the validators refuse and take what the Rust ones do: a container
# name of 64 characters is taken and one of 65 is not; a platform is Linux's;
# a port of 65535 is taken and 65536 is not. Catches: an off-by-one bound.
def test_the_validators_hold_their_bounds() raises:
    var name = String()
    for _ in range(64):
        name += "a"
    assert_false(Bool(container_name_refusal(name)))
    assert_true(Bool(container_name_refusal(name + "a")))
    assert_true(Bool(container_name_refusal(String(".a"))))
    assert_false(Bool(container_name_refusal(String("a.b_c-d"))))
    assert_false(Bool(https_url_refusal(String("https://h.example:65535"))))
    assert_true(Bool(https_url_refusal(String("https://h.example:65536"))))
    assert_false(Bool(https_url_refusal(String("https://h.example:0080"))))
    assert_equal(
        https_url_refusal(String("http://h.example")).value(),
        "not an https://<host>[:<port>] URL: \"http://h.example\" (it must start with https://)",
    )
    assert_equal(
        https_url_refusal(String("https://h.example/x")).value(),
        "not an https://<host>[:<port>] URL: \"https://h.example/x\" (only a host and a port, no path, user or query)",
    )
    assert_equal(
        https_url_refusal(String("https://:1")).value(),
        "not an https://<host>[:<port>] URL: \"https://:1\" (the host is empty or the port is not 1 to 65535)",
    )
    assert_false(Bool(platform_refusal(String("linux-x86_64"))))
    assert_false(Bool(platform_refusal(String("linux-arm64"))))
    assert_equal(
        platform_refusal(String("macos-arm64")).value(),
        "not a platform of the coordinator's image: \"macos-arm64\" (linux-x86_64 or linux-arm64)",
    )


# Proves: `main_with` runs `db-backup` on the machine: a dump command given by
# absolute path writes `hostkeeper-db-1.dump`, the exit status is 0 and the
# file's text is the command's output; a dump command that fails leaves no
# second dump and the exit status is 1. Catches: a verb that parses and runs
# nothing, a failure that exits 0.
def test_main_with_runs_a_backup_and_reports_a_failed_one() raises:
    var dir = _scratch("backup")
    chmod_path(dir, 0o700)
    var dump: List[String] = ["db-backup", "--into", dir.copy(), "--keep", "2", "--", "/bin/sh", "-c", "printf dump"]
    var ok = main_with(dump)
    assert_equal(ok, 0)
    assert_equal(read_text(join(dir, "hostkeeper-db-1.dump")), "dump")
    var fail: List[String] = ["db-backup", "--into", dir.copy(), "--keep", "2", "--", "/bin/sh", "-c", "exit 3"]
    var bad = main_with(fail)
    assert_equal(bad, 1)
    var names = list_names(dir, "list " + dir)
    assert_equal(len(names), 1)
    assert_equal(names[0], "hostkeeper-db-1.dump")


# Proves: `main_with` answers 2 for a refused command line, 0 for `--version`
# and 1 for an update that cannot read its CA bundle, before it asks the
# network anything. Catches: exit statuses that swap, an update that goes on
# without roots.
def test_main_with_exit_statuses() raises:
    var unknown: List[String] = ["--bogus"]
    var version: List[String] = ["--version"]
    assert_equal(main_with(unknown), 2)
    assert_equal(main_with(version), 0)
    var dir = _scratch("update")
    var args: List[String] = [
        "--download-dir",
        dir.copy(),
        "--coordinator-url",
        "https://c.example.com",
        "--ca-file",
        "/c",
        "--ca-bundle",
        join(dir, "no-such-bundle.pem"),
    ]
    assert_equal(main_with(args), 1)


def test_a_port_with_a_letter_is_refused() raises:
    """A coordinator URL whose port holds a non-digit is refused with the
    host-or-port reason, not read as a number."""
    assert_equal(
        https_url_refusal(String("https://h.example:80a")).value(),
        "not an https://<host>[:<port>] URL: \"https://h.example:80a\" (the host is empty or the port is not 1 to 65535)",
    )


def _root_pem() -> String:
    """komira's test root certificate."""
    return String(
        "-----BEGIN CERTIFICATE-----\n"
        "MIIDOjCCAiKgAwIBAgIUL+tVwI06lBOxNkCi4+ybAbBf6vIwDQYJKoZIhvcNAQEL\n"
        "BQAwIzEhMB8GA1UEAwwYa29taXJhX2h0dHAgVGVzdCBSb290IENBMB4XDTI2MDkx\n"
        "NTAwMDAwMFoXDTM2MDkxMjAwMDAwMFowIzEhMB8GA1UEAwwYa29taXJhX2h0dHAg\n"
        "VGVzdCBSb290IENBMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAz2xx\n"
        "ZC7stVW5viy1U4Hfg/OuwuieFX3Mh0bmy1M/Oqp/5VmbK9Ej9NWITuGdaDasVdF1\n"
        "Pwjtf2AAdUBMTj33ic7V6zBv2KJdKz0lX57OAvkXmFte6BzAfH4x9GD50FN0P5lR\n"
        "IKRqhqPvdWZ/JapzyT9qCHzAnawnyX7Omwg2lIFyAdxEfF78pHlo/bkmGZoNrWme\n"
        "ZD+EV1U0qn09AXfvOHu0EYmhS1x7UwtB7dXgVSjbd6QLFYtOootOreCRDvNZL4hb\n"
        "QrEQluWjrC+Jz+aizK1NFubpztpJzikvFltGipJjXfqdegiQ6AWkhntP88/KpcsB\n"
        "gbOrBsj0IGWf5v92rwIDAQABo2YwZDAdBgNVHQ4EFgQUM2M353qchkPIcADf7MGq\n"
        "vGUzWbUwHwYDVR0jBBgwFoAUM2M353qchkPIcADf7MGqvGUzWbUwEgYDVR0TAQH/\n"
        "BAgwBgEB/wIBADAOBgNVHQ8BAf8EBAMCAQYwDQYJKoZIhvcNAQELBQADggEBAGcV\n"
        "2S2P/mIMXEdqlWiuFtev7J0kR9UH+ArgER2uF/tBYmatuV1yyGYsUib8MU0YgWA7\n"
        "OPJRXmUh8r0pgQHJcgxb2rWykDOOLSJ3cCY9IHcCs6fHMgocYKYossVYa6zmZgpV\n"
        "C8tiCepgvvXdsgnyt3qqWApE/tqcp4Mtr5ivsYzjbnu8DBEt4a245sV/qHgAEz77\n"
        "moB8gb8OiOttvhmrDNkDaNlD85fPlwJLEUTsO4YpgRpsr+Dy4+xle9DeylZ8PSHB\n"
        "A5SMd2fS+AH2zDU4fjEJzk4XI4ztVlsOnX9fwPJGcgu6tEOBcNyRuod6wSqAkcdv\n"
        "syLPHd+jRNKe+6wHopk=\n"
        "-----END CERTIFICATE-----\n"
    )


def _update_args(dir: String, bundle: String) -> List[String]:
    """An update whose download directory is not there, with `bundle` as its
    CA bundle."""
    return [
        "--download-dir",
        join(dir, "absent"),
        "--coordinator-url",
        "https://c.example.com",
        "--ca-file",
        "/c",
        "--ca-bundle",
        bundle.copy(),
    ]


def test_main_with_reaches_the_update_past_a_good_ca_bundle() raises:
    """An update whose CA bundle holds a real certificate builds its client and
    goes on to run, and ends with exit status 1 because its download directory
    is not a directory, without any network."""
    var dir = _scratch("update_roots")
    var bundle = join(dir, "roots.pem")
    write_file(bundle, _root_pem(), "write the bundle")
    assert_equal(main_with(_update_args(dir, bundle)), 1)


def test_main_with_refuses_a_ca_bundle_tls_cannot_read() raises:
    """An update whose CA bundle names a certificate with nothing readable in
    it ends with exit status 1 and makes no request."""
    var dir = _scratch("update_bad_roots")
    var bundle = join(dir, "bad.pem")
    write_file(bundle, "-----BEGIN CERTIFICATE-----\nbm90IGEgY2VydA==\n-----END CERTIFICATE-----\n", "write the bundle")
    assert_equal(main_with(_update_args(dir, bundle)), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
