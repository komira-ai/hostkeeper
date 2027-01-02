# =============================================================================
# test_flags_serve.mojo -- the flags of `serve` this build reads, checks and refuses: socket addresses, ranges, times, `--job-every`
# and the parts of the Rust this build does not serve, each refused by name.
# =============================================================================
#
# Tests flags_serve.mojo and flags_groups.mojo (config.rs `Serve`, config_listen.rs, config_database.rs, config_xcode.rs,
# config_job_server.rs, alerts_thresholds.rs). The defaults and the relations between flags are test_flags.mojo's.
#
# - each flag the build does not serve is refused by its name with exit status 2 and the text `hostkeeper-coordinator: <flag> is not
#   served by this build: <why>` (and a line end), by exact equality;
# - a bad value of such a flag keeps the parser's words, because the value is checked first;
# - `--job-every alerts=..` and `--job-every xcode-feed=..` are refused, and the name check comes first.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from cli_flags import CliError, CliErrorKind

from hostkeeper_coordinator.flags_groups import SocketAddr, parse_socket_addr
from hostkeeper_coordinator.flags_serve import ServeFlags, job_every_refusal, job_names, serve_flags

comptime FILES = "it names a file of the file store, and this build keeps its state in the database of --database-dsn-file"
comptime XCODE = "the Xcode store is not routed in this build"
comptime ALERTS = "the alerts are not observed in this build"


def _base() -> List[String]:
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
    ]


def _with(*extra: String) -> List[String]:
    var args = _base()
    for word in extra:
        args.append(word.copy())
    return args^


def _with_ca(*extra: String) -> List[String]:
    """`_with(extra)` with the flags that turn enrollment on, which a flag of the CA requires."""
    var args = _base()
    for word in ["--ca-key-file", "/ca.key", "--server-cert-file", "/server.pem", "--server-name", "localhost"]:
        args.append(String(word))
    for word in extra:
        args.append(word.copy())
    return args^


def _refusal(args: List[String]) raises -> CliError:
    try:
        _ = serve_flags(args)
    except e:
        return e^
    raise Error("the command line was taken")


def _invalid(spec: String, value: String, reason: String) -> String:
    return String("error: invalid value '", value, "' for '", spec, "': ", reason, "\n\nFor more information, try '--help'.\n")


def _not_served(what: String, why: String) -> String:
    return String("hostkeeper-coordinator: ", what, " is not served by this build: ", why, "\n")


def _expect_not_served(args: List[String], what: String, why: String) raises:
    var refused = _refusal(args)
    assert_true(refused.kind == CliErrorKind.INVALID_VALUE, what)
    assert_equal(refused.exit_status, 2)
    assert_equal(refused.text, _not_served(what, why))
    assert_false(refused.to_stdout())


# Proves: each flag of the file store is refused by its name with the exact text and exit status 2, and the flags that the store's
# others need (`--enrollment-dir` needs the CA, the server certificate and a name) are given beside it. Catches: a flag of the file
# store that is read and then dropped, leaving an operator to think the file store runs.
def test_the_flags_of_the_file_store_are_refused_by_name() raises:
    _expect_not_served(_with("--state-file", "/s"), "--state-file", FILES)
    _expect_not_served(_with("--ops-file", "/o"), "--ops-file", FILES)
    _expect_not_served(_with("--audit-max-bytes", "100"), "--audit-max-bytes", FILES)
    _expect_not_served(_with("--audit-retained-segments", "3"), "--audit-retained-segments", FILES)
    _expect_not_served(
        _with(
            "--enrollment-dir",
            "/e",
            "--ca-key-file",
            "/ca.key",
            "--server-cert-file",
            "/s.pem",
            "--server-name",
            "n.example",
        ),
        "--enrollment-dir",
        FILES,
    )


# Proves: the flags of the Xcode store are refused by name (`--xcode-dir`, `--xcode-max-bytes`, a non-empty `--xcode-feed-url`), and
# an empty `--xcode-feed-url` is taken. Catches: a feed address that the coordinator reads and never uses.
def test_the_flags_of_the_xcode_store_are_refused_by_name() raises:
    _expect_not_served(_with("--xcode-dir", "/x"), "--xcode-dir", XCODE)
    _expect_not_served(_with("--xcode-max-bytes", "5"), "--xcode-max-bytes", XCODE)
    _expect_not_served(_with("--xcode-feed-url", "https://xcode.example/feed"), "--xcode-feed-url", XCODE)
    _ = serve_flags(_with("--xcode-feed-url", ""))


# Proves: the flags of the alerts are refused by name (the job server's metrics address when it is not empty, and each threshold),
# and an empty metrics address is taken. Catches: a threshold that is read and never used.
def test_the_flags_of_the_alerts_are_refused_by_name() raises:
    _expect_not_served(_with("--job-server-metrics-url", "http://jobs.example:9/metrics"), "--job-server-metrics-url", ALERTS)
    _expect_not_served(_with("--alert-refuses-jobs-secs", "10"), "--alert-refuses-jobs-secs", ALERTS)
    _expect_not_served(_with("--alert-silent-host-secs", "10"), "--alert-silent-host-secs", ALERTS)
    _expect_not_served(_with("--alert-cert-window-secs", "10"), "--alert-cert-window-secs", ALERTS)
    _expect_not_served(_with("--alert-unhealthy-secs", "10"), "--alert-unhealthy-secs", ALERTS)
    _expect_not_served(_with("--alert-restarts", "3"), "--alert-restarts", ALERTS)
    _expect_not_served(_with("--alert-cause-window-secs", "10"), "--alert-cause-window-secs", ALERTS)
    _ = serve_flags(_with("--job-server-metrics-url", ""))


# Proves: a value of a flag this build refuses is checked first, so a value the Rust's type refuses keeps the parser's words: a
# count of 0 where 1 is the least, an `--alert-restarts` that does not fit 32 bits, an `--audit-max-bytes` of 0. Catches: a refusal by
# name that hides a bad value.
def test_a_bad_value_of_a_refused_flag_keeps_the_words_of_the_parser() raises:
    assert_equal(
        _refusal(_with("--xcode-max-bytes", "0")).text,
        _invalid("--xcode-max-bytes <BYTES>", "0", "0 is not in 1..18446744073709551615"),
    )
    assert_equal(
        _refusal(_with("--alert-silent-host-secs", "0")).text,
        _invalid("--alert-silent-host-secs <ALERT_SILENT_HOST_SECS>", "0", "0 is not in 1..18446744073709551615"),
    )
    assert_equal(
        _refusal(_with("--alert-restarts", "4294967296")).text,
        _invalid("--alert-restarts <ALERT_RESTARTS>", "4294967296", "number too large to fit in target type"),
    )
    assert_equal(
        _refusal(_with("--audit-max-bytes", "0")).text,
        _invalid("--audit-max-bytes <AUDIT_MAX_BYTES>", "0", "number would be zero for non-zero type"),
    )


# Proves: `--job-every alerts=..` and `--job-every xcode-feed=..` are refused by name with the value in the text, `prune` and
# `request-expiry` are taken, and the name check comes first: an unknown job or a period of 0 for those jobs keeps the parser's
# words. Catches: a period given to a job this build does not run and dropped.
def test_the_jobs_this_build_does_not_run_are_refused_by_name() raises:
    _expect_not_served(
        _with("--job-every", "alerts=5"), "--job-every alerts=5", "the job alerts is not run by this build"
    )
    _expect_not_served(
        _with("--job-every=xcode-feed=86400"), "--job-every xcode-feed=86400", "the job xcode-feed is not run by this build"
    )
    _expect_not_served(
        _with("--job-every", "prune=9", "--job-every", "alerts=3"),
        "--job-every alerts=3",
        "the job alerts is not run by this build",
    )
    var kept = serve_flags(_with("--job-every", "prune=9", "--job-every", "request-expiry=4"))
    assert_equal(len(kept.job_every), 2)
    assert_equal(kept.job_every[0], "prune=9")
    assert_equal(kept.job_every[1], "request-expiry=4")
    assert_equal(
        _refusal(_with("--job-every", "alerts=0")).text,
        _invalid("--job-every <NAME=SECS>", "alerts=0", '"0" is not a number of seconds of at least 1'),
    )
    assert_equal(
        _refusal(_with("--job-every", "sweep=5")).text,
        _invalid("--job-every <NAME=SECS>", "sweep=5", 'no job is named "sweep": one of alerts, request-expiry, prune, xcode-feed'),
    )


# Proves: `job_every_refusal` says why a `NAME=SECS` is none, word for word, and is empty for each job with a period of 1 or more, and
# `job_names` lists the four jobs in the Rust's order. Catches: a reason that differs from the Rust's, and a name lost.
def test_job_every_gives_the_reason_of_the_rust() raises:
    var names = job_names()
    assert_equal(len(names), 4)
    assert_equal(names[0], "alerts")
    assert_equal(names[1], "request-expiry")
    assert_equal(names[2], "prune")
    assert_equal(names[3], "xcode-feed")
    for name in names:
        assert_false(Bool(job_every_refusal(String(name, "=1"))))
        assert_false(Bool(job_every_refusal(String(name, "=18446744073709551615"))))
    assert_equal(job_every_refusal("prune").value(), '"prune" is not NAME=SECS')
    assert_equal(job_every_refusal("").value(), '"" is not NAME=SECS')
    assert_equal(job_every_refusal("Prune=5").value(), 'no job is named "Prune": one of alerts, request-expiry, prune, xcode-feed')
    assert_equal(job_every_refusal("=5").value(), 'no job is named "": one of alerts, request-expiry, prune, xcode-feed')
    assert_equal(job_every_refusal("prune=0").value(), '"0" is not a number of seconds of at least 1')
    assert_equal(job_every_refusal("prune=1s").value(), '"1s" is not a number of seconds of at least 1')
    assert_equal(job_every_refusal("prune=18446744073709551616").value(), '"18446744073709551616" is not a number of seconds of at least 1')
    assert_equal(job_every_refusal("prune=5=6").value(), '"5=6" is not a number of seconds of at least 1')


# Proves: a socket address is `<IPv4>:<port>` or `[<IPv6>]:<port>` and is read as Rust's `SocketAddr::from_str` reads it, and written
# as its `Display` writes it (an IPv6 address in its shortest form, a mapped IPv4 address in the mixed form). Catches: a port past
# 65535, a missing port or bracket, a scope id and a bare IPv6 address taken for an address.
def test_a_socket_address_is_read_and_written_as_rust_does() raises:
    var written = List[String]()
    var shown = List[String]()
    written.append("192.0.2.4:5")
    shown.append("192.0.2.4:5")
    written.append("0.0.0.0:0")
    shown.append("0.0.0.0:0")
    written.append("255.255.255.255:65535")
    shown.append("255.255.255.255:65535")
    written.append("127.0.0.1:0008")
    shown.append("127.0.0.1:8")
    written.append("[::1]:5")
    shown.append("[::1]:5")
    written.append("[0:0:0:0:0:0:0:1]:5")
    shown.append("[::1]:5")
    written.append("[2001:DB8:0:0:0:0:0:1]:443")
    shown.append("[2001:db8::1]:443")
    written.append("[::]:9")
    shown.append("[::]:9")
    written.append("[::ffff:192.0.2.4]:5")
    shown.append("[::ffff:192.0.2.4]:5")
    for i in range(len(written)):
        var parsed = parse_socket_addr(written[i])
        assert_true(Bool(parsed), written[i])
        assert_equal(String(parsed.value()), shown[i])
    for text in [
        "",
        "192.0.2.4",
        "192.0.2.4:",
        ":5",
        "192.0.2.4:65536",
        "192.0.2.4:-1",
        "192.0.2.4:5x",
        "1.2.3:5",
        "192.0.2.4.5:6",
        "256.1.1.1:5",
        "localhost:5",
        "::1:5",
        "[::1]",
        "[::1]5",
        "[::1]:",
        "[::1:5",
        "[::1%1]:5",
        "[192.0.2.4]:5",
        " 192.0.2.4:5",
        "192.0.2.4:5 ",
    ]:
        assert_false(Bool(parse_socket_addr(text)), text)
    var a = parse_socket_addr("[::1]:5").value().copy()
    assert_true(a == parse_socket_addr("[0::1]:5").value().copy())
    assert_true(a != parse_socket_addr("[::1]:6").value().copy())
    assert_true(a != parse_socket_addr("[::2]:5").value())


# Proves: each listener flag is normalised to its `Display` text and refused, with exit status 2, as `invalid socket address syntax`
# when it is no socket address; the LAN address is an IP address alone. Catches: a listener text that is kept as typed, and one that
# is accepted and fails at the bind.
def test_the_listener_flags_are_normalised_and_refused_in_the_words_of_the_parser() raises:
    var flags = serve_flags(
        _with(
            "--health-listen",
            "[0:0:0:0:0:0:0:1]:9",
            "--heartbeat-proxy-protocol-from",
            "198.51.100.0/24",
        )
    )
    assert_equal(flags.health_listen.value(), "[::1]:9")
    assert_equal(len(flags.heartbeat_proxy_protocol_from), 1)
    assert_equal(flags.heartbeat_proxy_protocol_from[0], "198.51.100.0/24")

    var bad = _refusal(_with("--health-listen", "localhost:9"))
    assert_true(bad.kind == CliErrorKind.INVALID_VALUE)
    assert_equal(bad.exit_status, 2)
    assert_equal(bad.text, _invalid("--health-listen <HEALTH_LISTEN>", "localhost:9", "invalid socket address syntax"))

    var heartbeat = List[String]()
    heartbeat.append("--heartbeat-listen")
    heartbeat.append("192.0.2.10")
    heartbeat.append("--private-listen")
    heartbeat.append("127.0.0.1:8444")
    heartbeat.append("--tls-cert")
    heartbeat.append("/c")
    heartbeat.append("--tls-key")
    heartbeat.append("/k")
    heartbeat.append("--client-ca")
    heartbeat.append("/ca")
    heartbeat.append("--oidc-config")
    heartbeat.append("/o")
    heartbeat.append("--database-dsn-file")
    heartbeat.append("/dsn")
    heartbeat.append("--halt-marker-file")
    heartbeat.append("/halt")
    assert_equal(
        _refusal(heartbeat).text,
        _invalid("--heartbeat-listen <HEARTBEAT_LISTEN>", "192.0.2.10", "invalid socket address syntax"),
    )



# Proves: `--private-listen` that is no socket address is refused in the parser's words, and `--control-listen`, its old name, is
# refused alike in its own. Catches: an alias whose value escapes the address check.
def test_the_private_listener_and_its_old_name_are_checked_alike() raises:
    var args = List[String]()
    for word in [
        "--heartbeat-listen",
        "192.0.2.10:8443",
        "--private-listen",
        "127.0.0.1:99999",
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
    ]:
        args.append(String(word))
    assert_equal(
        _refusal(args).text,
        _invalid("--private-listen <PRIVATE_LISTEN>", "127.0.0.1:99999", "invalid socket address syntax"),
    )
    args[2] = "--control-listen"
    assert_equal(
        _refusal(args).text,
        _invalid("--control-listen <CONTROL_LISTEN>", "127.0.0.1:99999", "invalid socket address syntax"),
    )


# Proves: the ranges of the flags are the Rust's, each refused in the parser's words and taken at both ends: `--live-rollouts`
# 1..=16, `--host-cert-validity-secs` 60..=604800, `--repository-descriptor-max-bytes` 1..=65536, `--repository-discover-secs` at
# least 1, `--tls-reload-secs` at least 1, `--max-pending-enrollments` at least 1, and the console's. Catches: a range that is
# off by one, and one that is not checked.
def test_the_ranges_are_the_ones_of_the_rust_and_taken_at_both_ends() raises:
    var live = "--live-rollouts <LIVE_ROLLOUTS>"
    assert_equal(_refusal(_with("--live-rollouts", "0")).text, _invalid(live, "0", "0 is not in 1..=16"))
    assert_equal(_refusal(_with("--live-rollouts", "17")).text, _invalid(live, "17", "17 is not in 1..=16"))
    assert_equal(serve_flags(_with("--live-rollouts", "1")).live_rollouts, 1)
    assert_equal(serve_flags(_with("--live-rollouts", "16")).live_rollouts, 16)

    var validity = "--host-cert-validity-secs <HOST_CERT_VALIDITY_SECS>"
    assert_equal(_refusal(_with_ca("--host-cert-validity-secs", "59")).text, _invalid(validity, "59", "59 is not in 60..=604800"))
    assert_equal(_refusal(_with_ca("--host-cert-validity-secs", "604801")).text, _invalid(validity, "604801", "604801 is not in 60..=604800"))
    assert_equal(serve_flags(_with_ca("--host-cert-validity-secs", "60")).host_cert_validity_secs, 60)
    assert_equal(serve_flags(_with_ca("--host-cert-validity-secs", "604800")).host_cert_validity_secs, 604800)

    var descriptor = "--repository-descriptor-max-bytes <REPOSITORY_DESCRIPTOR_MAX_BYTES>"
    assert_equal(_refusal(_with("--repository-descriptor-max-bytes", "0")).text, _invalid(descriptor, "0", "0 is not in 1..=65536"))
    assert_equal(
        _refusal(_with("--repository-descriptor-max-bytes", "65537")).text, _invalid(descriptor, "65537", "65537 is not in 1..=65536")
    )
    assert_equal(serve_flags(_with("--repository-descriptor-max-bytes", "65536")).repository_descriptor_max_bytes, 65536)

    assert_equal(
        _refusal(_with("--repository-discover-secs", "0")).text,
        _invalid("--repository-discover-secs <REPOSITORY_DISCOVER_SECS>", "0", "0 is not in 1..18446744073709551615"),
    )
    assert_equal(
        _refusal(_with("--tls-reload-secs", "0")).text,
        _invalid("--tls-reload-secs <TLS_RELOAD_SECS>", "0", "0 is not in 1..18446744073709551615"),
    )
    assert_equal(serve_flags(_with("--tls-reload-secs", "1")).tls_reload_secs, 1)
    assert_equal(
        _refusal(_with("--console-max-sessions", "257")).text,
        _invalid("--console-max-sessions <CONSOLE_MAX_SESSIONS>", "257", "257 is not in 1..=256"),
    )
    assert_equal(serve_flags(_with("--console-max-sessions", "256")).console_max_sessions, 256)
    assert_equal(
        _refusal(_with("--console-ipmi-cipher", "21")).text,
        _invalid("--console-ipmi-cipher <CONSOLE_IPMI_CIPHER>", "21", "21 is not in 0..=20"),
    )
    assert_equal(serve_flags(_with("--console-ipmi-cipher", "0")).console_ipmi_cipher, 0)


# Proves: the times of `--enrollment-request-ttl`, `--record-approve-for` and `--record-approve-max` are read as seconds by `config_secs`
# and refused, with exit status 2, in its words inside the parser's; the CA the first needs is given. Catches: a time read as
# a plain number of seconds, and a refusal that names no flag.
def test_the_times_are_read_as_seconds_and_refused_in_the_words_of_config_secs() raises:
    var ca = List[String]()
    ca.append("--ca-key-file")
    ca.append("/ca.key")
    ca.append("--server-cert-file")
    ca.append("/s.pem")
    ca.append("--server-name")
    ca.append("n.example")
    var args = _base()
    args.append("--enrollment-request-ttl")
    args.append("90m")
    for i in range(len(ca)):
        args.append(ca[i])
    assert_equal(serve_flags(args).enrollment_request_ttl, 5400)

    var bad = _base()
    bad.append("--enrollment-request-ttl")
    bad.append("0h")
    for i in range(len(ca)):
        bad.append(ca[i])
    assert_equal(
        _refusal(bad).text,
        _invalid(
            "--enrollment-request-ttl <ENROLLMENT_REQUEST_TTL>", "0h", '"0h" is no time: a request waits at least one second'
        ),
    )

    var window = serve_flags(_with("--record-approve-for", "2h", "--record-approve-max", "3d"))
    assert_equal(window.record_approve_for, 7200)
    assert_equal(window.record_approve_max, 259200)
    assert_equal(
        _refusal(_with("--record-approve-for", "5x")).text,
        _invalid(
            "--record-approve-for <RECORD_APPROVE_FOR>", "5x", '"5x" is not a time like 90m or 72h: digits, then s, m, h or d'
        ),
    )
    assert_equal(
        _refusal(_with("--record-approve-max", "0d")).text,
        _invalid(
            "--record-approve-max <RECORD_APPROVE_MAX>",
            "0d",
            "\"0d\" is no time: a record's approval window lasts at least one second",
        ),
    )


# Proves: `--token-file` style flags that hold a path are kept as typed, and `was_given` and `given` name a flag as `--name`. Catches:
# a flag that is read into the wrong field, and one that `was_given` does not know.
def test_the_files_are_kept_as_typed_and_the_given_flags_are_named() raises:
    var flags = serve_flags(
        _with(
            "--tokens-file",
            "/etc/t.toml",
            "--operator-token-file",
            "/etc/op",
            "--ui-dir",
            "/ui",
            "--legacy-service",
            "kbf",
        )
    )
    assert_equal(flags.tokens_file.value(), "/etc/t.toml")
    assert_equal(flags.operator_token_file.value(), "/etc/op")
    assert_equal(flags.ui_dir.value(), "/ui")
    assert_true(flags.was_given("--ui-dir"))
    assert_true(flags.was_given("--heartbeat-listen"))
    assert_false(flags.was_given("--state-file"))
    assert_equal(flags.tls_cert, "/c")
    assert_equal(flags.tls_key, "/k")
    assert_equal(flags.client_ca, "/ca")
    assert_equal(flags.oidc_config, "/o")
    assert_equal(flags.database_dsn_file, "/dsn")
    assert_equal(flags.halt_marker_file, "/halt")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
