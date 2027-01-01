# =============================================================================
# test_local_hosts.mojo -- the host side of the local verbs: the ports each platform's maker builds, the verb chosen by the
# platform, the daemon's own version, who holds a lock file, and what `activate` says of an answer it did not expect.
# =============================================================================
#
# The port of the parts of crates/hostkeeper-daemon/src/local.rs (`main`, `activate_with`, `said`, `holder`, `activate_on`) that
# the Rust tests of tests/activate_lock.rs and tests/activate.rs reach only through a Linux host, and of the Rust unit tests of
# `holder`. Not ported: the macOS arm of the Rust `main` as a test of a Mac (here a Mac is refused `no_adapters`, as the build for
# another platform does in the Rust).
#
# Changes from the Rust:
#   * `SystemdHost.make` and `OpenrcHost.make` are the Mojo makers of the ports (Rust's `AdaptersOf`); a test asks them for the
#     ports over a rig's files and reads the ports' fields: no program is run (the runners are made, never asked).
#   * `run_local_for` is `run_local` with the platform and the host's files given, so a test chooses the arm.
#   * `own_version_of` is the read of the daemon's own version; the build's `VERSION` always parses, so only a test gives it a text
#     that does not.
#   * `tell_activate` is the part of `activate_on` that says the answer; a test hands it an answer the verb does not give today.
# No test asserts a time, and none needs root.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_config.names import Version
from hostkeeper_steps._sys import lstat, write_private

from hostkeeper_daemon.defaults import DEADMAN_POLL_SECS
from hostkeeper_daemon.host_files import ConsoleFiles, HostFiles
from hostkeeper_daemon.local import (
    EXIT_REFUSED,
    OpenrcHost,
    SystemdHost,
    activate_with,
    holder,
    own_version_of,
    run_local_for,
    tell_activate,
)
from hostkeeper_daemon.local_args import ActivateArgs, LocalVerb, PinArgs, RenewArgs, UnpinArgs
from hostkeeper_daemon.platform import PlatformKind
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.settings import EXIT_CONFIG, EXIT_FAILED
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.streams import Stream, Streams
from hostkeeper_daemon.testing_assert import name, succeeded
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon.testing_rig import PlainRig
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime NOT_KEPT = "hostkeeper activate: refused: not_kept: web 1.0.0 is not kept on this host, which keeps none\n"


def _files(rig: PlainRig) -> HostFiles:
    """The host's files of the rig, none of them there."""
    return HostFiles(
        stores=rig.dir.join("stores.toml"),
        pki=rig.dir.join("pki"),
        console=Optional[ConsoleFiles](),
        repositories=Optional[String](),
        os_root=rig.dir.join("os"),
    )


def _args(rig: PlainRig, pin: Bool) raises -> ActivateArgs:
    """`hostkeeper activate --service web --version 1.0.0 [--pin]` on the rig's directories."""
    return ActivateArgs(rig.config, rig.state, rig.packages_dir, name("web"), Version.parse("1.0.0"), pin)


def _verb_activate(var args: ActivateArgs) -> LocalVerb:
    """The verb `activate` with `args`."""
    return LocalVerb(
        LocalVerb.ACTIVATE, Optional[ActivateArgs](args^), Optional[PinArgs](), Optional[UnpinArgs](), Optional[RenewArgs]()
    )


# Proves the systemd host's maker builds the ports of a systemd host and keeps every version: the unit directory is systemd's,
# the packages directory is the settings', the dead-man looks every `DEADMAN_POLL_SECS`, and the prune deletes nothing (a
# one-verb daemon does not know `--keep-versions`). Catches a maker that gives another platform's directories, or a prune that
# deletes versions during a local verb.
def test_the_systemd_host_makes_the_ports_of_a_systemd_host_that_prune_nothing() raises:
    var rig = PlainRig.new("local-systemd-host", NoHook())
    var ports = SystemdHost().make(rig.daemon_config(), rig.settings(), _files(rig), own_version())
    assert_true(ports.prune.keep_all, msg="the prune keeps every version")
    assert_equal(ports.roots.unit_dir(), "/etc/systemd/system")
    assert_equal(ports.roots.packages().dir(), rig.packages_dir)
    assert_true(ports.poll_secs == Optional[UInt64](DEADMAN_POLL_SECS), msg="the dead-man's poll")
    _ = rig^


# Proves the OpenRC host's maker builds the ports of an OpenRC host and keeps every version: the init script directory is
# OpenRC's, the packages directory is the settings', and the prune deletes nothing. Catches a maker that gives systemd's
# directories to an Alpine host, or a prune that deletes versions during a local verb.
def test_the_openrc_host_makes_the_ports_of_an_openrc_host_that_prune_nothing() raises:
    var rig = PlainRig.new("local-openrc-host", NoHook())
    var ports = OpenrcHost().make(rig.daemon_config(), rig.settings(), _files(rig), own_version())
    assert_true(ports.prune.keep_all, msg="the prune keeps every version")
    assert_equal(ports.roots.unit_dir(), "/etc/init.d")
    assert_equal(ports.roots.packages().dir(), rig.packages_dir)
    assert_true(ports.poll_secs == Optional[UInt64](DEADMAN_POLL_SECS), msg="the dead-man's poll")
    _ = rig^


# Proves `activate` runs on either maker's ports: over the rig's directories, with the lock taken, a service the host keeps
# nothing of is refused `not_kept` naming none, with no output and the refusal's status, for the systemd host and for the OpenRC
# host alike. Catches a maker whose ports do not reach the verb.
def test_activate_runs_over_each_platforms_ports() raises:
    var rig = PlainRig.new("local-activate-makers", NoHook())
    var out = Stream.buffer()
    var err = Stream.buffer()
    var code = activate_with(_args(rig, False), rig.settings(), _files(rig), SystemdHost(), out, err)
    assert_equal(code, EXIT_REFUSED)
    assert_equal(out.text(), "")
    assert_equal(err.text(), NOT_KEPT)
    var out2 = Stream.buffer()
    var err2 = Stream.buffer()
    var code2 = activate_with(_args(rig, False), rig.settings(), _files(rig), OpenrcHost(), out2, err2)
    assert_equal(code2, EXIT_REFUSED)
    assert_equal(out2.text(), "")
    assert_equal(err2.text(), NOT_KEPT)
    _ = rig^


# Proves the platform picks the ports `activate` runs on, and a Mac has none: on a systemd host and on an OpenRC host `activate`
# reaches the daemon config (a config that is not there exits with the config status, the daemon config's path first in the
# text, and the state directory is not made); on a Mac it says `no adapters for macOS` with the failure status before it reads
# anything. Catches a platform that is not given its arm of the verb, or a Mac given the ports of another platform.
def test_the_platform_chooses_the_ports_of_activate_and_a_mac_has_none() raises:
    var rig = PlainRig.new("local-platform-arms", NoHook())
    var missing = rig.dir.join("missing.toml")
    var kinds: List[PlatformKind] = [PlatformKind.LINUX, PlatformKind.OPENRC]
    for i in range(len(kinds)):
        var args = ActivateArgs(missing, rig.state, rig.packages_dir, name("web"), Version.parse("1.0.0"), False)
        var streams = Streams.captured()
        var code = run_local_for(kinds[i], _files(rig), _verb_activate(args^), streams)
        assert_equal(code, UInt8(EXIT_CONFIG), String(kinds[i]))
        assert_equal(streams.out.text(), "")
        assert_true(streams.err.text().startswith("hostkeeper activate: " + missing + ": "), msg=streams.err.text())
        assert_false(Bool(lstat(rig.state)), "the state directory is not made")
    # Only a build for another system than macOS has no macOS adapters; a Mac's build has them, and `activate` with them would
    # reach for the Mac's real launchd directories.
    comptime if not CompilationTarget.is_macos():
        var mac = Streams.captured()
        var code = run_local_for(PlatformKind.MACOS, _files(rig), _verb_activate(_args(rig, False)), mac)
        assert_equal(code, UInt8(EXIT_FAILED))
        assert_equal(mac.out.text(), "")
        assert_equal(mac.err.text(), "hostkeeper activate: this build of hostkeeper has no adapters for macOS\n")
        assert_false(Bool(lstat(rig.state)), "the state directory is not made")
    _ = rig^


# Proves `renew` is wired to the verb: `hostkeeper renew` run through the local verbs exits with the refusal's status and says
# on standard error that this build cannot ask the daemon to renew, writing nothing to standard output. Catches a renew that is not
# wired to its verb, or one that claims to have renewed.
def test_the_renew_verb_is_refused_until_the_enrollment_lands() raises:
    var rig = PlainRig.new("local-renew-verb", NoHook())
    var verb = LocalVerb(
        LocalVerb.RENEW,
        Optional[ActivateArgs](),
        Optional[PinArgs](),
        Optional[UnpinArgs](),
        Optional[RenewArgs](RenewArgs(rig.dir.join("pki"))),
    )
    var streams = Streams.captured()
    var code = run_local_for(PlatformKind.LINUX, _files(rig), verb, streams)
    assert_equal(code, EXIT_REFUSED)
    assert_equal(streams.out.text(), "")
    assert_equal(
        streams.err.text(), "hostkeeper renew: refused: not_implemented: this build cannot ask the daemon to renew\n"
    )
    _ = rig^


# Proves the daemon's own version is read as major.minor.patch and refused otherwise: `1.2.3` is that version, and `1.2` is
# `StartError.own_version` carrying the text of the version error, with the failure status. Catches an own version that is not
# checked, or a refusal that loses the reason.
def test_the_own_version_is_read_or_refused() raises:
    assert_true(own_version_of("1.2.3") == HostkeeperVersion(UInt64(1), UInt64(2), UInt64(3)), msg="1.2.3")
    var reason = String()
    try:
        _ = HostkeeperVersion.parse("1.2")
    except bad:
        reason = String(bad)
    assert_true(reason.byte_length() > 0, msg="the version error is told")
    var refused = Optional[StartError]()
    try:
        _ = own_version_of("1.2")
    except e:
        refused = Optional[StartError](e^)
    assert_true(Bool(refused), msg="refused")
    assert_equal(refused.value().kind, StartError.OWN_VERSION)
    assert_equal(String(refused.value()), "this daemon's own version is not major.minor.patch: " + reason)
    assert_equal(refused.value().exit_code(), EXIT_FAILED)


# Proves who holds a lock is read from the lock file as Rust reads a pid: the Mojo daemon's ten-digit text, the Rust daemon's bare
# pid and a leading `+` name the daemon with that pid; the largest `u32` is read; a value above it, a text with a letter or a sign
# in it, a lone `+`, an empty file and a file that is not there name another process. Catches a pid that is read as another number,
# a value that wraps, or a holder named when nobody can be.
def test_the_holder_of_a_lock_is_named_only_by_a_pid() raises:
    var scratch = Scratch.new("local-holder")
    var named = List[String]()
    var texts: List[String] = [
        "0000000042\n",
        "7",
        "+9\n",
        "4294967295",
        "4294967296",
        "12ab",
        "-3",
        "+",
        "",
        "99999999999999999999",
    ]
    var want: List[String] = [
        "the daemon (pid 42)",
        "the daemon (pid 7)",
        "the daemon (pid 9)",
        "the daemon (pid 4294967295)",
        "another process",
        "another process",
        "another process",
        "another process",
        "another process",
        "another process",
    ]
    for i in range(len(texts)):
        var path = scratch.join("lock" + String(i))
        write_private(path, texts[i].as_bytes())
        assert_equal(holder(path), want[i], "the text `" + texts[i] + "`")
        named.append(path)
    assert_equal(holder(scratch.join("no-such-lock")), "another process")
    assert_equal(len(named), len(texts))


# Proves `activate` says what it was told, whatever the answer: a reply that says the order is running is said as a `busy`
# refusal with the refusal's status and nothing on standard output; a success on a host that keeps no link says `none` for both
# links, and `, pinned at <version>` when `--pin` was given. Catches an answer `activate` does not say, or a link that is not
# there said as a version.
def test_activate_says_a_running_answer_and_links_that_are_not_there() raises:
    var rig = PlainRig.new("local-tell-activate", NoHook())
    var daemon = rig.daemon()

    var out = Stream.buffer()
    var err = Stream.buffer()
    var busy = tell_activate(daemon.ctx, _args(rig, False), Reply.running(), out, err)
    assert_equal(busy, EXIT_REFUSED)
    assert_equal(out.text(), "")
    assert_equal(err.text(), "hostkeeper activate: refused: busy\n")

    var out2 = Stream.buffer()
    var err2 = Stream.buffer()
    var ok = tell_activate(daemon.ctx, _args(rig, False), succeeded(), out2, err2)
    assert_equal(ok, UInt8(0))
    assert_equal(out2.text(), "web: none is current, none previous\n")
    assert_equal(err2.text(), "")

    var out3 = Stream.buffer()
    var err3 = Stream.buffer()
    var pinned = tell_activate(daemon.ctx, _args(rig, True), succeeded(), out3, err3)
    assert_equal(pinned, UInt8(0))
    assert_equal(out3.text(), "web: none is current, none previous, pinned at 1.0.0\n")
    assert_equal(err3.text(), "")
    _ = rig^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
