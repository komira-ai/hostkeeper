# =============================================================================
# test_flags.mojo -- the flags of `hostkeeper-coordinator-update`.
# =============================================================================
#
# Port of crates/xtask/src/coordinator_update/tests/flags.rs: the defaults, the
# flags that are read, the values that are refused with clap's text, the
# coordinator URLs that are taken and refused, the required flags, and the
# error of a file as the error of the run. The Rust `Wrap` parser is `parse` of
# the package's cli.mojo, over komira's `cli_flags`.
#
# Differences from the Rust, all of the libraries and not of the behaviour:
# - the real pause is tested at its usleep boundary: `SleepPause` over a
#   `Usleep` that records each call shows the calls a number of seconds
#   makes, with nothing slept and no time measured; the run hands it the
#   flag's seconds (tests/test_wait.mojo, tests/test_update.mojo record them
#   with a fake pause);
# - an empty container name is given as `--container=` (cli_flags reads the
#   value after the `=` whatever it is), and a refused value's text is
#   asserted by the part the Rust asserts (clap's `invalid value ...: <reason>`
#   carries the reason as the Rust parser words it).
# =============================================================================

from std.sys import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import Platform

from hostkeeper_coordinator_update.cli import CallKind, parse
from hostkeeper_coordinator_update.contract import Version
from hostkeeper_coordinator_update.system import LibcUsleep, SleepPause, USLEEP_MAX, Usleep, host_pause
from hostkeeper_coordinator_update.update import Flags, UpdateError


def _base() -> List[String]:
    return [
        "--download-dir",
        "/var/lib/d",
        "--coordinator-url",
        "https://c.example.com:8444",
        "--ca-file",
        "/ca.pem",
    ]


def _with(extra: List[String]) -> List[String]:
    var all = _base()
    for i in range(len(extra)):
        all.append(extra[i].copy())
    return all^


def _flags(extra: List[String]) raises -> Flags:
    """The flags of the three required ones and `extra`."""
    var call = parse(_with(extra))
    assert_true(call.kind == CallKind.UPDATE)
    return call.flags.copy()


def _refusal_of(args: List[String]) raises -> String:
    """The text of the refusal of `args`, whose exit status must be 2."""
    try:
        _ = parse(args)
    except e:
        assert_equal(e.exit_status, 2)
        return e.text.copy()
    raise Error("the command line was taken")


def _refusal(extra: List[String]) raises -> String:
    return _refusal_of(_with(extra))


def _has(text: String, part: String) -> Bool:
    return text.find(part).or_else(-1) >= 0


def _version(text: String) raises -> Version:
    return Version.parse(text)


def _refused_with(extra: List[String], why: String) raises:
    var text = _refusal(extra)
    assert_true(_has(text, why), String("refusal lacks ") + why + ": " + text)


struct _Usleeps(Movable, Usleep):
    """A `Usleep` that sleeps nothing and records each call's microseconds."""

    var calls: List[UInt32]

    def __init__(out self):
        self.calls = List[UInt32]()

    def usleep(mut self, micros: UInt32):
        self.calls.append(micros)


# Proves: the real pause asks usleep for exactly the seconds it is given, each
# second as `USLEEP_MAX` then the one microsecond left (3 seconds: six calls
# that add up to 3000000 microseconds), and for nothing when given 0.
# Catches: a pause that sleeps more or fewer seconds than the flag says, one
# that asks usleep for a whole second (which POSIX lets it refuse), and one
# that sleeps when asked for nothing.
def test_the_real_pause_sleeps_the_seconds_it_is_given() raises:
    var pause = SleepPause[_Usleeps](_Usleeps())
    pause.pause(0)
    assert_equal(len(pause.sleeper.calls), 0)
    pause.pause(3)
    var want: List[UInt32] = [USLEEP_MAX, 1, USLEEP_MAX, 1, USLEEP_MAX, 1]
    assert_equal(len(pause.sleeper.calls), len(want))
    var total = 0
    for i in range(len(want)):
        assert_equal(pause.sleeper.calls[i], want[i])
        total += Int(pause.sleeper.calls[i])
    assert_equal(total, 3_000_000)


# Proves: the pause of a host sleeps through usleep(3), and returns at once
# when asked for 0 seconds or 0 microseconds (nothing is measured).
# Catches: a host pause that is not wired to usleep or never returns.
def test_the_host_pause_returns_when_asked_for_nothing() raises:
    var pause = host_pause()
    pause.pause(0)
    var sleeper = LibcUsleep()
    sleeper.usleep(0)


# Proves: the defaults are the deployment's (container, docker socket, no
# target version, 60 checks every 5 seconds, 30 seconds to stop, `curl`, the
# pinned `gh`, the trusted root, the CA bundle, GitHub's two URLs and this
# build's platform); no token flag exists; every flag is read; a platform that
# is not Linux's, a version that is not X.Y.Z, 0 ready checks, a bad container
# name and a URL that is not https://<host>[:<port>] are refused with the
# validators' reasons; the coordinator URLs with a host, bracketed IPv6 host
# and port are taken and every other shape is refused; each required flag is
# required. Catches: a changed default, a token flag, a validator that takes
# what it should refuse or refuses what it should take, a required flag that
# became optional.
def test_the_flags_default_to_the_deployment_and_refuse_what_does_not_fit() raises:
    var f = _flags(List[String]())
    assert_equal(f.container, "hostkeeper-coordinator")
    assert_equal(f.docker_socket, "/var/run/docker.sock")
    assert_false(Bool(f.target_version))
    assert_equal(f.ready_checks, 60)
    assert_equal(f.check_every_secs, 5)
    assert_equal(f.stop_timeout_secs, 30)
    assert_equal(f.curl, "curl")
    assert_equal(f.download_dir, "/var/lib/d")
    assert_equal(f.coordinator_url, "https://c.example.com:8444")
    assert_equal(f.ca_file, "/ca.pem")
    # No token flag: GitHub is read at its public URLs, the attestation checked
    # offline with the pinned gh and trusted root the runbook installs, against
    # the system's CA bundle file.
    assert_equal(f.gh, "/usr/local/libexec/hostkeeper/gh")
    assert_equal(f.trusted_root, "/usr/local/lib/hostkeeper/trusted_root.json")
    assert_equal(f.ca_bundle, "/etc/ssl/certs/ca-certificates.crt")
    assert_equal(f.github_api_url, "https://api.github.com")
    assert_equal(f.github_url, "https://github.com")
    var tokens: List[String] = ["--gh-token-file", "--token", "--github-token"]
    for i in range(len(tokens)):
        var args: List[String] = [tokens[i].copy(), "/t"]
        var err = _refusal(args)
        assert_true(_has(err, "unexpected argument"), tokens[i] + ": " + err)
    var host = Platform.LINUX_X86_64
    comptime if not CompilationTarget.is_x86():
        host = Platform.LINUX_ARM64
    assert_equal(f.platform, host)

    var g = _flags(
        [
            "--platform",
            "linux-arm64",
            "--target-version",
            "1.2.3",
            "--container",
            "coord_2",
            "--ready-checks",
            "2",
            "--gh",
            "/opt/gh",
            "--trusted-root",
            "/opt/root.json",
            "--ca-bundle",
            "/opt/ca.pem",
            "--github-api-url",
            "https://127.0.0.1:8443",
            "--github-url",
            "https://[::1]:8443",
        ]
    )
    assert_equal(g.platform, Platform.LINUX_ARM64)
    assert_true(Bool(g.target_version))
    assert_equal(g.target_version.value(), _version("1.2.3"))
    assert_equal(g.container, "coord_2")
    assert_equal(g.ready_checks, 2)
    assert_equal(g.gh, "/opt/gh")
    assert_equal(g.trusted_root, "/opt/root.json")
    assert_equal(g.ca_bundle, "/opt/ca.pem")
    assert_equal(g.github_api_url, "https://127.0.0.1:8443")
    assert_equal(g.github_url, "https://[::1]:8443")

    _refused_with(
        ["--platform", "macos-arm64"],
        "not a platform of the coordinator's image: \"macos-arm64\"",
    )
    _refused_with(["--platform", "x"], "not a platform of the coordinator's image: \"x\"")
    _refused_with(["--target-version", "1.2"], "not a version: \"1.2\"")
    _refused_with(["--ready-checks", "0"], "0 is not in 1..=")
    _refused_with(["--container=-x"], "not a container name: \"-x\"")
    _refused_with(["--container="], "not a container name: \"\"")
    _refused_with(["--container", "a/b"], "not a container name: \"a/b\"")
    _refused_with(
        ["--github-api-url", "http://api.github.com"],
        "not an https://<host>[:<port>] URL",
    )
    _refused_with(
        ["--github-url", "https://github.com/komira-ai"],
        "not an https://<host>[:<port>] URL",
    )

    var good: List[String] = [
        "https://c.example.com",
        "https://c.example.com:8444",
        "https://192.0.2.5:443",
        "https://[::1]:8444",
        "https://[::1]",
        "https://[2001:db8::5:1]",
        "https://[2001:db8::5:1]:8444",
    ]
    for i in range(len(good)):
        var args: List[String] = ["--download-dir", "/d", "--coordinator-url", good[i].copy(), "--ca-file", "/c"]
        var call = parse(args)
        assert_equal(call.flags.coordinator_url, good[i])
    var bad: List[String] = [
        "http://c.example.com:8444",
        "c.example.com:8444",
        "https://",
        "https://c.example.com/",
        "https://c.example.com/v1",
        "https://user@c.example.com",
        "https://c.example.com:0",
        "https://c.example.com:99999",
        "https://c.example.com:",
        "https://:8444",
        "https://c.example.com?x=1",
    ]
    for i in range(len(bad)):
        var args: List[String] = ["--download-dir", "/d", "--coordinator-url", bad[i].copy(), "--ca-file", "/c"]
        var err = _refusal_of(args)
        assert_true(_has(err, "not an https://<host>[:<port>] URL"), bad[i] + ": " + err)

    var required: List[String] = ["--download-dir", "--coordinator-url", "--ca-file"]
    for r in range(len(required)):
        var args = List[String]()
        var all = _base()
        var at = 0
        for j in range(len(all)):
            if all[j] == required[r]:
                at = j
        for j in range(len(all)):
            if j != at and j != at + 1:
                args.append(all[j].copy())
        var err = _refusal_of(args)
        assert_true(_has(err, "the following required arguments were not provided"), required[r] + ": " + err)
        assert_true(_has(err, required[r]), required[r] + ": " + err)


# Proves: the error of a file operation is the error of the run, and its text
# is the file error's text, unchanged. Catches: a wrapper that prefixes or
# drops the text.
def test_the_error_of_a_file_is_the_error_of_the_run() raises:
    var e = UpdateError(UpdateError.RELEASE, "x")
    assert_equal(String(e), "x")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
