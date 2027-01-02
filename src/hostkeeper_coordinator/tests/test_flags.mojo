# =============================================================================
# test_flags.mojo -- the command line of `hostkeeper-coordinator`: the verbs, the defaults of `serve`, the relations between its flags
# and what it takes and refuses beside the listeners and the database.
# =============================================================================
#
# Ports, each under its Rust name or in its substance:
# - the_flags_are_parsed_and_refused_as_the_usage_says (crates/hostkeeper-coordinator/tests/config.rs): the help, no verb, `serve`
#   alone, an unknown flag, a bad address, a reload of 0. The exit statuses are the `CliError`s' (0 for the help, 2 for a refusal); the
#   process exits of `main_with` are held by test_cli.mojo.
# - the_release_channel_flags_are_gone, the_retired_mdm_flags_are_accepted_and_ignored (its parsing and `given` half: the start's
#   `warn` is test_start's),
#   the_prefixes_default_to_the_hostkeeper_namespaces_and_the_legacy_service_to_none,
#   the_old_flag_name_is_a_hidden_alias_and_both_together_are_refused
# - the_health_opt_in_is_a_listed_flag_that_needs_a_health_listener, the_drain_delay_is_fifteen_seconds_unless_given
#   (crates/hostkeeper-coordinator/tests/health_listen.rs)
# - the_database_flags_default_to_the_design_and_each_sets_its_option, the_database_flags_refuse_what_cannot_run,
#   job_every_parses_name_equals_seconds_for_each_job, job_every_refuses_what_is_not_a_job_and_a_period,
#   job_tick_is_the_flag_in_seconds_and_five_by_default, session_touch_secs_is_thirty_by_default
#   (crates/hostkeeper-coordinator/src/config_database_tests.rs: the flags' half; `options`, `job_periods` and `job_tick` are
#   store_open's and jobs'.)
# and the verbs `ssh-ca` and `check-ca` (ssh_ca.rs, ca_check.rs). The parts this build does not serve, and the ranges of the other
# flags, are test_flags_serve.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from cli_flags import CliError, CliErrorKind

from hostkeeper_coordinator_ssh.config_ssh import SigningKey
from hostkeeper_coordinator_ssh.ssh_sign import PasswordAuth

from hostkeeper_coordinator.flags import CheckCaCall, SshCaCall, program
from hostkeeper_coordinator.flags_serve import ServeFlags, serve_command, serve_flags


def _base() -> List[String]:
    """The fewest flags of `serve` that parse."""
    return [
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
        "--tokens-file",
        "/t",
    ]


def _with(*extra: String) -> List[String]:
    var args = _base()
    for word in extra:
        args.append(word.copy())
    return args^


def _words(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _flags(args: List[String]) raises -> ServeFlags:
    return serve_flags(args)


def _refusal(args: List[String]) raises -> CliError:
    """The error `serve_flags` raises for `args`."""
    try:
        _ = serve_flags(args)
    except e:
        return e^
    raise Error("the command line was taken")


def _program_refusal(args: List[String]) raises -> CliError:
    """The error the program's parser raises for `args`."""
    try:
        _ = program().parse(args)
    except e:
        return e^
    raise Error("the command line was taken")


def _invalid(spec: String, value: String, reason: String) -> String:
    """The text of a refused value, as clap writes it."""
    return String("error: invalid value '", value, "' for '", spec, "': ", reason, "\n\nFor more information, try '--help'.\n")


def _missing(specs: String) -> String:
    """The start of the text of a command line that lacks the flags `specs` (each on its own line, two spaces in)."""
    return String("error: the following required arguments were not provided:", specs, "\n\nUsage: ")


# Proves: `--help` of the program and of `serve` answer for standard output (exit status 0) and name the verbs and the flags the
# Rust's help names, while the hidden ones (`--rollout-file`, `--control-listen`) and the retired ones are not in it, and neither are
# the verbs of the file store. Catches: a help that lists what is hidden, or lacks a verb.
def test_the_help_names_the_verbs_and_the_visible_flags() raises:
    var top = _program_refusal(_words("--help"))
    assert_true(top.kind == CliErrorKind.HELP)
    assert_equal(top.exit_status, 0)
    assert_true(top.to_stdout())
    assert_true("serve" in top.text)
    assert_true("ssh-ca" in top.text)
    assert_true("check-ca" in top.text)
    assert_false("backup" in top.text)
    assert_false("restore" in top.text)
    assert_false("export" in top.text)

    var help = serve_command().help()
    for flag in [
        "--heartbeat-listen",
        "--private-listen",
        "--tokens-file",
        "--operator-token-file",
        "--oidc-config",
        "--legacy-service",
        "--role-uri-prefix",
        "--host-role-uri-prefix",
        "--health-listen-wildcard",
        "--database-dsn-file",
        "--ssh-ca-secret-file",
        "--console-operators-file",
        "--job-every <NAME=SECS>",
    ]:
        assert_true(flag in help, String(flag, " is missing from ", help))
    for hidden in ["--rollout-file", "--control-listen", "--mdm-listen", "--mdm-listen-wildcard", "--proxy-cache-dir", "--mac-serial-allowlist"]:
        assert_false(hidden in help, String(hidden, " is hidden"))
    assert_true("[default: 15]" in help)


# Proves: no verb, `serve` with none of its required flags, an unknown flag, an address that is no address and a reload of 0 seconds are
# refused with exit status 2, each in the parser's words. Catches: a command line taken that the Rust refuses.
def test_the_flags_are_parsed_and_refused_as_the_usage_says() raises:
    var none = _program_refusal(List[String]())
    assert_true(none.kind == CliErrorKind.MISSING_SUBCOMMAND)
    assert_equal(none.exit_status, 2)
    assert_true(none.text.startswith("error: 'hostkeeper-coordinator' requires a subcommand but one was not provided\n  [subcommands: serve, ssh-ca, check-ca, help]"))

    var bare = _program_refusal(_words("serve"))
    assert_true(bare.kind == CliErrorKind.MISSING_REQUIRED)
    assert_equal(bare.exit_status, 2)

    var unknown = _refusal(_with("--no-such-flag"))
    assert_true(unknown.kind == CliErrorKind.UNKNOWN_ARGUMENT)
    assert_equal(unknown.exit_status, 2)
    assert_equal(unknown.argument, "--no-such-flag")

    var bad_address = _refusal(_words("--heartbeat-listen", "not-an-address"))
    assert_true(bad_address.exit_status == 2)

    var reload = _refusal(_with("--tls-reload-secs", "0"))
    assert_true(reload.kind == CliErrorKind.INVALID_VALUE)
    assert_equal(reload.exit_status, 2)
    assert_equal(reload.text, _invalid("--tls-reload-secs <TLS_RELOAD_SECS>", "0", "0 is not in 1..18446744073709551615"))


# Proves: the verbs of the file store (`backup`, `restore`, `export`) are not declared, so the parser refuses them as unknown
# subcommands with exit status 2. Catches: a verb of the file store that is parsed and then does nothing.
def test_the_verbs_of_the_file_store_are_not_declared() raises:
    for verb in ["backup", "restore", "export", "no-such-verb"]:
        var refused = _program_refusal(_words(verb))
        assert_true(refused.kind == CliErrorKind.UNKNOWN_SUBCOMMAND, verb)
        assert_equal(refused.exit_status, 2)
        assert_equal(refused.argument, verb)


# Proves: `--release-channel` and its two deadlines are no flags of `serve`, so a command line that passes one is refused as an unknown
# argument (exit status 2) and the help names none of them. Catches: a flag of a release channel that is taken again.
def test_the_release_channel_flags_are_gone() raises:
    assert_false("release-channel" in serve_command().help())
    for flag in ["--release-channel", "--release-channel-connect-secs", "--release-channel-timeout-secs"]:
        var refused = _refusal(_with(flag, "https://channel.example"))
        assert_true(refused.kind == CliErrorKind.UNKNOWN_ARGUMENT, flag)
        assert_equal(refused.exit_status, 2)
        assert_equal(refused.argument, flag)
    _ = _flags(_base())


# Proves: the fewest flags give the defaults of the Rust: the prefixes are the hostkeeper namespaces, no legacy service, a reload
# every 60 seconds, a quiet start of 30, a clock skew of 120, one live rollout, a discovery of 20 seconds and a descriptor of 65536
# bytes, the host certificate valid 7 days, the approval windows 24 hours and 7 days, a request that waits 72 hours, and the UI
# directory, the CA and the enrollment's names absent; given, the prefixes and the legacy service are what was given. Catches: a
# default that differs from the Rust's or from the help's.
def test_the_prefixes_default_to_the_hostkeeper_namespaces_and_the_legacy_service_to_none() raises:
    var flags = _flags(_base())
    assert_equal(flags.role_uri_prefix, "urn:hostkeeper:role:")
    assert_equal(flags.host_role_uri_prefix, "urn:hostkeeper:host-role:")
    assert_false(Bool(flags.legacy_service))
    assert_equal(flags.tls_reload_secs, 60)
    assert_equal(flags.quiet_secs, 30)
    assert_equal(flags.clock_skew_secs, 120)
    assert_equal(flags.live_rollouts, 1)
    assert_equal(flags.repository_discover_secs, 20)
    assert_equal(flags.repository_descriptor_max_bytes, 65536)
    assert_equal(flags.host_cert_validity_secs, 604800)
    assert_equal(flags.enrollment_request_ttl, 259200)
    assert_equal(flags.record_approve_for, 86400)
    assert_equal(flags.record_approve_max, 604800)
    assert_false(Bool(flags.ui_dir))
    assert_false(Bool(flags.ca_key_file))
    assert_false(Bool(flags.max_pending_enrollments))
    assert_false(flags.ca_init)
    assert_equal(len(flags.server_names), 0)
    assert_false(Bool(flags.rollout_file))
    assert_false(Bool(flags.config))

    var given = _flags(
        _with(
            "--legacy-service",
            "kbf",
            "--role-uri-prefix",
            "urn:kbf:role:",
            "--host-role-uri-prefix",
            "urn:kbf:host-role:",
        )
    )
    assert_equal(given.role_uri_prefix, "urn:kbf:role:")
    assert_equal(given.host_role_uri_prefix, "urn:kbf:host-role:")
    assert_equal(given.legacy_service.value(), "kbf")


# Proves: the flags of the login, the console, the SSH CA and the maintenance have the defaults of the Rust. Catches: a default of a
# group that differs from the Rust's.
def test_the_groups_of_flags_have_the_defaults_of_the_rust() raises:
    var flags = _flags(_base())
    assert_equal(flags.initial_password_secs, 3600)
    assert_equal(flags.password_memory_kib, 19456)
    assert_equal(flags.password_iterations, 2)
    assert_equal(flags.password_parallelism, 1)
    assert_equal(flags.password_min_length, 12)
    assert_equal(flags.session_idle_secs, 1800)
    assert_equal(flags.session_max_secs, 43200)
    assert_equal(flags.session_max_count, 256)
    assert_equal(flags.login_max_failures, 5)
    assert_equal(flags.login_lockout_secs, 900)
    assert_equal(flags.login_max_hashes, 2)
    assert_equal(flags.login_max_tracked, 4096)
    assert_equal(flags.console_ipmitool, "/usr/bin/ipmitool")
    assert_equal(flags.console_ipmi_cipher, 3)
    assert_equal(flags.console_ipmi_privilege, "administrator")
    assert_equal(flags.console_ipmi_timeout_s, 1)
    assert_equal(flags.console_ipmi_retries, 2)
    assert_equal(flags.console_attach_s, 30)
    assert_equal(flags.console_max_sessions, 8)
    assert_equal(flags.console_idle_s, 1800)
    assert_equal(flags.console_total_s, 28800)
    assert_equal(flags.console_connect_timeout_s, 5)
    assert_equal(flags.console_quiet_s, 10)
    assert_equal(flags.macos_update_via, "daemon")
    assert_false(Bool(flags.ssh_ca_secret_file))
    assert_equal(flags.ssh_max_tunnels, 16)
    assert_true(flags.ssh.ssh_signing_key == SigningKey.CURRENT)
    assert_true(flags.ssh.ssh_password_auth == PasswordAuth.KEEP)
    assert_equal(flags.ssh.ssh_cert_ttl_s, 3600)
    assert_equal(flags.ssh.ssh_login_user_linux, "root")
    assert_equal(flags.ssh.ssh_login_user_macos, "")
    assert_equal(flags.ssh.ssh_live_s, 120)
    assert_equal(flags.ssh.ssh_idle_s, 900)
    assert_equal(flags.ssh.ssh_max_session_s, 28800)
    assert_equal(flags.ssh.ssh_dial_timeout_s, 5)
    assert_equal(flags.ssh.ssh_max_tunnels_per_operator, 4)
    assert_equal(flags.ssh.ssh_revoke_poll_s, 10)
    assert_equal(flags.ssh.ssh_drain_s, 600)


# Proves: `--control-listen`, the name `--private-listen` had, is taken in its place and is not in the help; giving both is refused with
# exit status 2 naming `--private-listen`; giving neither is refused as a missing required flag, with the usage line. Catches: a
# rename that breaks a start line already deployed, or one that lets both names set the flag.
def test_the_old_flag_name_is_a_hidden_alias_and_both_together_are_refused() raises:
    var args = _words(
        "--heartbeat-listen",
        "192.0.2.1:1",
        "--control-listen",
        "192.0.2.1:2",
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
        "--tokens-file",
        "/t",
    )
    var flags = _flags(args)
    assert_equal(flags.private_listen, "192.0.2.1:2")
    assert_true(flags.was_given("--control-listen"))
    assert_false(flags.was_given("--private-listen"))

    var both = _base()
    both.append("--control-listen")
    both.append("192.0.2.1:3")
    var conflict = _refusal(both)
    assert_true(conflict.kind == CliErrorKind.CONFLICT)
    assert_equal(conflict.exit_status, 2)
    assert_true("--private-listen" in conflict.text, conflict.text)

    var neither = _words(
        "--heartbeat-listen",
        "192.0.2.1:1",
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
    var missing = _refusal(neither)
    assert_true(missing.kind == CliErrorKind.MISSING_REQUIRED)
    assert_equal(missing.exit_status, 2)
    assert_equal(
        missing.text,
        (
            "error: the following required arguments were not provided:\n  --private-listen <PRIVATE_LISTEN>\n\nUsage:"
            " hostkeeper-coordinator serve [OPTIONS] --heartbeat-listen <HEARTBEAT_LISTEN> --private-listen <PRIVATE_LISTEN>"
            " --tls-cert <TLS_CERT> --tls-key <TLS_KEY> --client-ca <CLIENT_CA> --database-dsn-file <DATABASE_DSN_FILE>"
            " --halt-marker-file <HALT_MARKER_FILE> --oidc-config <OIDC_CONFIG>\n\nFor more information, try '--help'.\n"
        ),
    )


# Proves: the health opt-in is a listed flag that takes no value and needs a health listener: off unless given, refused with a value
# (exit status 2), refused alone as a missing `--health-listen`, and taken with it. Catches: an opt-in on by default, or one that a
# deploy gives with no health listener and reads as if it did something.
def test_the_health_opt_in_is_a_listed_flag_that_needs_a_health_listener() raises:
    assert_true("--health-listen-wildcard" in serve_command().help())
    assert_false(_flags(_with("--health-listen", "127.0.0.1:9")).health_listen_wildcard)

    var valued = _refusal(_with("--health-listen", "127.0.0.1:9", "--health-listen-wildcard=true"))
    assert_true(valued.kind == CliErrorKind.UNEXPECTED_VALUE)
    assert_equal(valued.exit_status, 2)

    var alone = _refusal(_with("--health-listen-wildcard"))
    assert_true(alone.kind == CliErrorKind.MISSING_REQUIRED)
    assert_equal(alone.exit_status, 2)
    assert_true(alone.text.startswith(_missing("\n  --health-listen <HEALTH_LISTEN>")), alone.text)

    var on = _flags(_with("--health-listen", "0.0.0.0:9", "--health-listen-wildcard"))
    assert_true(on.health_listen_wildcard)
    assert_equal(on.health_listen.value(), "0.0.0.0:9")


# Proves: `--drain-delay-secs` is 15 unless given and takes the number of seconds it is given, 0 included; a value that is not a whole
# number of seconds is refused with exit status 2. Catches: a default that cuts connections an edge still sends to the old instance, or
# a flag that is read as something else.
def test_the_drain_delay_is_fifteen_seconds_unless_given() raises:
    assert_equal(_flags(_base()).drain_delay_secs, 15)
    assert_equal(_flags(_with("--drain-delay-secs", "0")).drain_delay_secs, 0)
    assert_equal(_flags(_with("--drain-delay-secs", "20")).drain_delay_secs, 20)
    for refused in ["-1", "1.5", "soon"]:
        var error = _refusal(_with(String("--drain-delay-secs=", refused)))
        assert_equal(error.exit_status, 2)
        assert_true(error.kind == CliErrorKind.INVALID_VALUE, refused)
        assert_equal(
            error.text,
            _invalid("--drain-delay-secs <DRAIN_DELAY_SECS>", refused, "invalid digit found in string"),
        )


# Proves: the flags that need another name it when they are given alone, each in the parser's words and the order the flags are
# declared, and are taken when it is there: the LAN listener needs the CA, its wildcard needs the listener and the address, the
# address needs the wildcard, a LAN name needs the listener, the CA needs the server certificate file and a name, and every SSH flag
# needs the SSH CA secret, which needs the operators file. Catches: a flag that is taken where the Rust refuses it.
def test_flags_that_need_others_say_which() raises:
    var lan = _refusal(_with("--lan-listen", "192.0.2.1:9"))
    assert_true(lan.kind == CliErrorKind.MISSING_REQUIRED)
    assert_true(lan.text.startswith(_missing("\n  --ca-key-file <CA_KEY_FILE>")), lan.text)
    var wildcard = _refusal(_with("--lan-listen-wildcard"))
    assert_true(wildcard.text.startswith(_missing("\n  --lan-listen <LAN_LISTEN>\n  --lan-address <LAN_ADDRESS>")), wildcard.text)
    var address = _refusal(_with("--lan-address", "192.0.2.5"))
    assert_true(address.text.startswith(_missing("\n  --lan-listen-wildcard")), address.text)
    var name = _refusal(_with("--lan-name", "a.example"))
    assert_true(name.text.startswith(_missing("\n  --lan-listen <LAN_LISTEN>")), name.text)
    var ca = _refusal(_with("--ca-key-file", "/ca.key"))
    assert_true(ca.text.startswith(_missing("\n  --server-cert-file <SERVER_CERT_FILE>\n  --server-name <SERVER_NAME>")), ca.text)
    var init = _refusal(_with("--ca-init"))
    assert_true(init.text.startswith(_missing("\n  --ca-key-file <CA_KEY_FILE>")), init.text)
    var ssh = _refusal(_with("--ssh-live-s", "30"))
    assert_true(ssh.text.startswith(_missing("\n  --ssh-ca-secret-file <FILE>")), ssh.text)
    var secret = _refusal(_with("--ssh-ca-secret-file", "/s"))
    assert_true(secret.text.startswith(_missing("\n  --ssh-operators-file <FILE>")), secret.text)
    var console = _refusal(_with("--console-operators-file", "/x"))
    assert_true(console.text.startswith(_missing("\n  --console-bmc-credential-file <FILE>")), console.text)

    var enrolled = _flags(
        _with(
            "--lan-listen",
            "0.0.0.0:9",
            "--lan-listen-wildcard",
            "--lan-address",
            "192.0.2.5",
            "--lan-name",
            "a.example",
            "--ca-key-file",
            "/ca.key",
            "--ca-init",
            "--server-cert-file",
            "/server.pem",
            "--server-name",
            "coordinator.example",
            "--server-name",
            "other.example",
            "--max-pending-enrollments",
            "9",
            "--ssh-ca-secret-file",
            "/s",
            "--ssh-operators-file",
            "/ops",
        )
    )
    assert_equal(enrolled.lan_listen.value(), "0.0.0.0:9")
    assert_true(enrolled.lan_listen_wildcard)
    assert_equal(enrolled.lan_address.value(), "192.0.2.5")
    assert_equal(len(enrolled.lan_names), 1)
    assert_equal(enrolled.lan_names[0], "a.example")
    assert_equal(enrolled.ca_key_file.value(), "/ca.key")
    assert_true(enrolled.ca_init)
    assert_equal(enrolled.server_cert_file.value(), "/server.pem")
    assert_equal(len(enrolled.server_names), 2)
    assert_equal(enrolled.server_names[1], "other.example")
    assert_equal(enrolled.max_pending_enrollments.value(), 9)
    assert_equal(enrolled.ssh_ca_secret_file.value(), "/s")
    assert_equal(enrolled.ssh.ssh_operators_file.value(), "/ops")


# Proves: the database and the halt marker are required, each in the parser's words. Catches: a start that takes no store.
def test_the_database_and_the_halt_marker_are_required() raises:
    var args = _words(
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
    )
    var refused = _refusal(args)
    assert_true(refused.kind == CliErrorKind.MISSING_REQUIRED)
    assert_equal(refused.exit_status, 2)
    assert_true(
        refused.text.startswith(_missing("\n  --database-dsn-file <DATABASE_DSN_FILE>\n  --halt-marker-file <HALT_MARKER_FILE>")), refused.text
    )


# Proves: the nineteen retired flags of the MDM, the Mac serial allowlist and the package proxy are accepted with the value shape they
# had (a value, and none for `--mdm-listen-wildcard`), are not in the help, are named by `retired_given` in the order of the Rust and
# by `given`, and the flags the Macs' daemons still use stay in the help; with none given, none is named. Catches: a release that
# rejects the flags a service of the release before passes, or one that names them in another order.
def test_the_retired_mdm_flags_are_accepted_and_ignored() raises:
    var names = [
        "mdm-listen",
        "mdm-command-timeout-s",
        "mdm-queue-sweep-s",
        "mdm-pkg-dir",
        "mdm-api-url",
        "mdm-api-key-file",
        "mdm-webhook-listen",
        "mdm-profile-identifier",
        "mdm-daemon-config",
        "mdm-stores",
        "mdm-macos-pkg",
        "mdm-pkg-allowlist",
        "mdm-host",
        "mdm-baseline-file",
        "mdm-baseline-check-s",
        "mdm-secrets-key-file",
        "mac-serial-allowlist",
        "proxy-cache-dir",
    ]
    assert_equal(len(names), 18)
    var help = serve_command().help()
    var args = _base()
    # Given in reverse, so that the order `retired_given` names them in is the Rust's and not the command line's.
    args.append("--mdm-listen-wildcard")
    for i in range(len(names) - 1, -1, -1):
        args.append(String("--", names[i]))
        args.append("some-value")
        assert_false(String("--", names[i]) in help, names[i])
    assert_false("--mdm-listen-wildcard" in help)
    var flags = _flags(args)
    var given = flags.retired_given()
    assert_equal(len(given), 19)
    for i in range(len(names)):
        assert_equal(given[i], String("--", names[i]))
    assert_equal(given[18], "--mdm-listen-wildcard")
    assert_true(flags.was_given("--mdm-host"))

    assert_equal(len(_flags(_base()).retired_given()), 0)
    assert_true("--host-role-uri-prefix" in help)
    assert_true("--tokens-file" in help)


# Proves: `--rollout-file` is accepted by the parser (the start refuses it) though it is not in the help. Catches: a parser that
# refuses it as an unknown flag, which would hide the start's explanation from an operator whose unit still names it.
def test_the_rollout_file_is_accepted_by_the_parser_and_hidden() raises:
    var flags = _flags(_with("--rollout-file", "/r"))
    assert_equal(flags.rollout_file.value(), "/r")
    assert_false("--rollout-file" in serve_command().help())


# Proves: the flags of the database default to the design (a pool of 4, a beat of 5 seconds, a lock timeout of 3000 ms, a retry after 5
# seconds, 6 attempts, a gate wait of 30000 ms, a touch of 30 seconds, a job tick of 5, a reorder of 30) and each sets its own field.
# Catches: a default that differs from the design and the help, and a flag read into another field.
def test_the_database_flags_default_to_the_design_and_each_sets_its_field() raises:
    var defaults = _flags(_base())
    assert_equal(defaults.database_pool, 4)
    assert_equal(defaults.instance_beat_secs, 5)
    assert_equal(defaults.migrate_ddl_lock_timeout_ms, 3000)
    assert_equal(defaults.migrate_retry_secs, 5)
    assert_equal(defaults.migrate_attempts, 6)
    assert_equal(defaults.operator_gate_wait_ms, 30000)
    assert_equal(defaults.session_touch_secs, 30)
    assert_equal(defaults.job_tick_secs, 5)
    assert_equal(defaults.beat_reorder_secs, 30)
    assert_equal(len(defaults.job_every), 0)

    var given = _flags(
        _with(
            "--database-pool",
            "2",
            "--instance-beat-secs",
            "9",
            "--migrate-ddl-lock-timeout-ms",
            "4999",
            "--migrate-retry-secs",
            "0",
            "--migrate-attempts",
            "1",
            "--operator-gate-wait-ms",
            "250",
            "--session-touch-secs",
            "0",
            "--job-tick-secs",
            "30",
            "--beat-reorder-secs",
            "44",
        )
    )
    assert_equal(given.database_pool, 2)
    assert_equal(given.instance_beat_secs, 9)
    assert_equal(given.migrate_ddl_lock_timeout_ms, 4999)
    assert_equal(given.migrate_retry_secs, 0)
    assert_equal(given.migrate_attempts, 1)
    assert_equal(given.operator_gate_wait_ms, 250)
    assert_equal(given.session_touch_secs, 0)
    assert_equal(given.job_tick_secs, 30)
    assert_equal(given.beat_reorder_secs, 44)


# Proves: a pool, a beat, a number of attempts, a wait for the gate or a job tick of 0 is refused as a zero of a non-zero type, a lock
# timeout of 0 or 5000 and more is refused as outside 1..=4999, and a reorder time of 0 or 45 and more as outside 1..45, each in the
# parser's words. Catches: a start with no writing session, a beat with no wait, a lock timeout that the statement timeout ends first,
# and a reorder time that keeps a host whose clock stepped back unbelieved until it counts as down.
def test_the_database_flags_refuse_what_cannot_run() raises:
    var zero = "number would be zero for non-zero type"
    var flags_named = ["--database-pool", "--instance-beat-secs", "--migrate-attempts", "--operator-gate-wait-ms", "--job-tick-secs"]
    var values_named = ["SESSIONS", "SECS", "N", "MS", "SECS"]
    for i in range(len(flags_named)):
        var spec = String(flags_named[i], " <", values_named[i], ">")
        var refused = _refusal(_with(flags_named[i], "0"))
        assert_true(refused.kind == CliErrorKind.INVALID_VALUE, flags_named[i])
        assert_equal(refused.exit_status, 2)
        assert_equal(refused.text, _invalid(spec, "0", zero))
    var lock = "--migrate-ddl-lock-timeout-ms <MS>"
    assert_equal(_refusal(_with("--migrate-ddl-lock-timeout-ms", "0")).text, _invalid(lock, "0", "0 is not in 1..=4999"))
    assert_equal(_refusal(_with("--migrate-ddl-lock-timeout-ms", "5000")).text, _invalid(lock, "5000", "5000 is not in 1..=4999"))
    var reorder = "--beat-reorder-secs <SECS>"
    assert_equal(_refusal(_with("--beat-reorder-secs", "0")).text, _invalid(reorder, "0", "0 is not in 1..45"))
    assert_equal(_refusal(_with("--beat-reorder-secs", "45")).text, _invalid(reorder, "45", "45 is not in 1..45"))
    assert_equal(_refusal(_with("--migrate-attempts", "4294967296")).text, _invalid("--migrate-attempts <N>", "4294967296", "number too large to fit in target type"))


# Proves: `--job-every` is read for each of the four jobs as its text, repeated values are kept in order, and the last of a job is left
# for the jobs to take. The two jobs this build does not run are refused by the start's parser (test_flags_serve.mojo). Catches: a job
# the flag does not name, and a value lost.
def test_job_every_keeps_each_value_in_order() raises:
    var flags = _flags(_with("--job-every", "prune=9", "--job-every", "request-expiry=8", "--job-every=prune=10"))
    assert_equal(len(flags.job_every), 3)
    assert_equal(flags.job_every[0], "prune=9")
    assert_equal(flags.job_every[1], "request-expiry=8")
    assert_equal(flags.job_every[2], "prune=10")


# Proves: `--job-every` refuses what has no `=`, a job that has no such name, a period of 0 and a period that is no number, each with
# the message that says what is wrong, in the parser's words. Catches: a typo in a job name that is accepted and changes nothing, and
# a period of 0 that would make a job due at every tick.
def test_job_every_refuses_what_is_not_a_job_and_a_period() raises:
    var spec = "--job-every <NAME=SECS>"
    var texts = List[String]()
    var reasons = List[String]()
    texts.append("nothing")
    reasons.append('"nothing" is not NAME=SECS')
    texts.append("sweep=5")
    reasons.append('no job is named "sweep": one of alerts, request-expiry, prune, xcode-feed')
    texts.append("alerts=0")
    reasons.append('"0" is not a number of seconds of at least 1')
    texts.append("prune=soon")
    reasons.append('"soon" is not a number of seconds of at least 1')
    texts.append("prune=-5")
    reasons.append('"-5" is not a number of seconds of at least 1')
    texts.append("prune=")
    reasons.append('"" is not a number of seconds of at least 1')
    for i in range(len(texts)):
        var refused = _refusal(_with(String("--job-every=", texts[i])))
        assert_true(refused.kind == CliErrorKind.INVALID_VALUE, texts[i])
        assert_equal(refused.exit_status, 2)
        assert_equal(refused.text, _invalid(spec, texts[i], reasons[i]))


# Proves: a reload of the TLS files is 60 seconds unless given. Catches: a default other than the help's.
def test_the_reload_is_sixty_seconds_unless_given() raises:
    assert_equal(_flags(_base()).tls_reload_secs, 60)
    assert_equal(_flags(_with("--tls-reload-secs", "5")).tls_reload_secs, 5)


# Proves: `ssh-ca init` reads its directory, and `ssh-ca sign` its key file, public key file, host id, operator and ttl, which is 3600
# seconds unless given and must be in 60..=28800; `ssh-ca` alone is refused for its missing verb. Catches: a verb that reads the
# other's flags, a ttl range that differs from the Rust's, and a missing verb taken.
def test_ssh_ca_reads_its_two_verbs() raises:
    var init = SshCaCall.from_parsed(program().parse(_words("ssh-ca", "init", "--out", "/d")).subcommand())
    assert_equal(init.verb, "init")
    assert_equal(init.out_dir, "/d")

    var sign = SshCaCall.from_parsed(
        program().parse(
            _words("ssh-ca", "sign", "--ca-key-file", "/k", "--public-key-file", "/p", "--host-id", "h1", "--operator", "alice")
        ).subcommand()
    )
    assert_equal(sign.verb, "sign")
    assert_equal(sign.ca_key_file, "/k")
    assert_equal(sign.public_key_file, "/p")
    assert_equal(sign.host_id, "h1")
    assert_equal(sign.operator, "alice")
    assert_equal(sign.ttl_s, 3600)

    for ttl in ["60", "28800"]:
        var taken = SshCaCall.from_parsed(
            program().parse(
                _words("ssh-ca", "sign", "--ca-key-file", "/k", "--public-key-file", "/p", "--host-id", "h1", "--operator", "a", "--ttl-s", ttl)
            ).subcommand()
        )
        assert_equal(String(taken.ttl_s), ttl)
    for ttl in ["59", "28801"]:
        var parsed = program().parse(
            _words("ssh-ca", "sign", "--ca-key-file", "/k", "--public-key-file", "/p", "--host-id", "h1", "--operator", "a", "--ttl-s", ttl)
        )
        var refused = CliError(CliErrorKind.MISUSE, String(), String(), 1)
        try:
            _ = SshCaCall.from_parsed(parsed.subcommand())
        except e:
            refused = e^
        assert_true(refused.kind == CliErrorKind.INVALID_VALUE, ttl)
        assert_equal(refused.exit_status, 2)
        assert_equal(refused.text, _invalid("--ttl-s <TTL_S>", ttl, String(ttl, " is not in 60..=28800")))

    assert_true(_program_refusal(_words("ssh-ca")).kind == CliErrorKind.MISSING_SUBCOMMAND)
    assert_true(_program_refusal(_words("ssh-ca", "init")).kind == CliErrorKind.MISSING_REQUIRED)
    assert_true(_program_refusal(_words("ssh-ca", "sign", "--ca-key-file", "/k")).kind == CliErrorKind.MISSING_REQUIRED)


# Proves: `check-ca enrollment` reads `--key-file`, `--certificate-file` and `--ca-sha256`, `check-ca ssh` reads `--key-file` and
# `--public-file`, each requires its flags, and `check-ca` alone is refused. Catches: a verb that lacks a flag or takes a flag of the
# other.
def test_check_ca_reads_its_two_verbs() raises:
    var enrollment = CheckCaCall.from_parsed(
        program().parse(
            _words("check-ca", "enrollment", "--key-file", "/k", "--certificate-file", "/c", "--ca-sha256", "ab")
        ).subcommand()
    )
    assert_equal(enrollment.verb, "enrollment")
    assert_equal(enrollment.key_file, "/k")
    assert_equal(enrollment.certificate_file, "/c")
    assert_equal(enrollment.ca_sha256, "ab")

    var ssh = CheckCaCall.from_parsed(
        program().parse(_words("check-ca", "ssh", "--key-file", "/k", "--public-file", "/p")).subcommand()
    )
    assert_equal(ssh.verb, "ssh")
    assert_equal(ssh.key_file, "/k")
    assert_equal(ssh.public_file, "/p")

    assert_true(_program_refusal(_words("check-ca")).kind == CliErrorKind.MISSING_SUBCOMMAND)
    var missing = _program_refusal(_words("check-ca", "enrollment", "--key-file", "/k"))
    assert_true(missing.kind == CliErrorKind.MISSING_REQUIRED)
    assert_true(
        missing.text.startswith(_missing("\n  --certificate-file <CERTIFICATE_FILE>\n  --ca-sha256 <CA_SHA256>")), missing.text
    )
    assert_true(_program_refusal(_words("check-ca", "ssh", "--key-file", "/k")).kind == CliErrorKind.MISSING_REQUIRED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
