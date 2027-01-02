# =============================================================================
# test_own_service.mojo -- how the daemon observes its own service, `hostkeeper`: its version confirmed against the file of that
# version in the binary directory its unit starts `current` of.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/own_service.rs: one of its four tests,
# the_sealed_executable_of_hostkeeper_is_its_file_in_the_binary_directory.
#
# Not ported (the Mac's set, which this package does not have until the macOS step H29: `Adapters.macos`, `hostkeeper_launchd`'s
# `FakeLaunchctl`, `print_args`, `PidInfo` and `Platform`, and `link_adapters.observation` of the coordinator link, H18):
#   * a_mac_daemon_observes_its_own_launchd_job_live_healthy_and_at_its_version,
#   * the_daemons_own_job_is_stopped_absent_or_mismatched_as_launchd_and_its_process_say and
#   * only_hostkeeper_with_no_unit_of_its_own_is_observed_through_the_daemons_job.
# The test ported here uses the Rust helper `mac_host` only for what it makes (a rig with hostkeeper's package sealed and a binary
# directory); its observer is the Linux one, over the rig's fake service manager and process table (`observer_with`).
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_observe.limits import Digest, same_digest
from hostkeeper_observe.observe import ServiceState, VersionView
from hostkeeper_observe.ports import ActiveState, ExeStat
from hostkeeper_observe.proc import digest_open_file
from hostkeeper_steps._sys import join, write_atomic
from hostkeeper_steps.layout import Layout

from hostkeeper_daemon.adapters import MAIN_UNIT
from hostkeeper_daemon.observer import OwnService, SealedExe, observe, observer_with
from hostkeeper_daemon.selfupdate_consts import binary_dir
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_orders import d, own_version
from hostkeeper_daemon.testing_rig import PlainRig

comptime HK = "hostkeeper"
"""The service of hostkeeper itself."""
comptime RUNS = "0.1.134"
"""The version the host runs."""
comptime BEFORE = "0.1.132"
"""The version before it, which a fallback puts back."""
comptime PID: UInt32 = 500
"""The pid of the daemon's process."""


def _host(label: String, version: String, staged: List[String]) raises -> PlainRig:
    """A host with hostkeeper's package of `version` installed and sealed, the binary directory holding `staged`, each with its own
    bytes and switched to in turn, and its `current` naming `version` when it is one of them (the last of `staged` otherwise)."""
    var rig = PlainRig.new(label, NoHook())
    _ = rig.running(HK, version)
    rig.store.seal(HK, version, d())
    var layout = Layout.new(binary_dir(rig.state))
    var found = False
    for i in range(len(staged)):
        var one = staged[i].copy()
        var file = "binary-" + one
        var text = "#!hostkeeper " + one + "\n"
        write_atomic(rig.dir.path, file, text.as_bytes())
        layout.stage(one, join(rig.dir.path, file))
        layout.switch(one)
        if one == version:
            found = True
    if found:
        layout.switch(version)
    return rig^


def _version_file(rig: PlainRig, version: String) -> String:
    return Layout.new(binary_dir(rig.state)).version_path(version)


def _digest_of(path: String) raises -> Digest:
    return digest_open_file(openat(at_cwd(), path, OpenFlags.READ_ONLY))


def _is(got: Optional[Digest], want: Digest) -> Bool:
    return Bool(got) and same_digest(got.value(), want)


# Proves the executable of a version of hostkeeper is the binary directory's file of it, whether or not that version's package is
# installed, and that the Linux observer confirms the daemon's version through `hostkeeper.service`: a version with a file there
# has its digest; one with no package of it, and its file in the binary directory, has the file's digest; one whose package is
# sealed and has no file there has none; a version that is no plain name has none; without the binary directory hostkeeper's is
# found through its unit as any service's (the macOS package has none); and the observer over a fake systemd that runs the unit
# `hostkeeper.service` as a process whose executable has that digest sees the service live, with no reason, at the version
# `current` of the binary directory names, confirmed. Catches a Linux daemon that cannot confirm the version of its own unit:
# `hostkeeper.service` starts `bin/current` of the binary directory, which is not under the package's `current`.
def test_the_sealed_executable_of_hostkeeper_is_its_file_in_the_binary_directory() raises:
    var staged = List[String]()
    staged.append(String(RUNS))
    var rig = _host("own-linux-sealed", RUNS, staged)
    var exe = SealedExe(rig.packages_dir, own_version()).with_binary_dir(binary_dir(rig.state))
    var digest = _digest_of(_version_file(rig, RUNS))
    assert_true(_is(exe.digest(HK, RUNS), digest))
    # No package of it, and its file in the binary directory: the file's digest.
    var before = String("before")
    write_atomic(rig.dir.path, "before", before.as_bytes())
    Layout.new(binary_dir(rig.state)).stage(BEFORE, join(rig.dir.path, "before"))
    var staged_digest = _digest_of(_version_file(rig, BEFORE))
    assert_true(_is(exe.digest(HK, BEFORE), staged_digest))
    # A runnable directory (docs/design/mojo-hostkeeper.md, step H33): its program's digest, not the directory's.
    write_atomic(rig.dir.path, "liba.dylib", String("a library").as_bytes())
    write_atomic(rig.dir.path, "program", String("a program").as_bytes())
    var libs = List[String]()
    libs.append(join(rig.dir.path, "liba.dylib"))
    var layout = Layout.new(binary_dir(rig.state))
    layout.stage_runnable("0.1.300", join(rig.dir.path, "program"), libs)
    var runnable = _digest_of(join(layout.version_path("0.1.300"), "hostkeeper"))
    assert_true(_is(exe.digest(HK, "0.1.300"), runnable))
    # Its package sealed, and no file of it in the binary directory: none.
    _ = rig.stage(HK, "0.1.200")
    rig.store.seal(HK, "0.1.200", d())
    assert_false(Bool(exe.digest(HK, "0.1.200")))
    # A version that is no plain name: none.
    assert_false(Bool(exe.digest(HK, "../bin")))
    # Without the binary directory, hostkeeper's version is found through its unit as any other's, and the macOS package has none.
    var plain = SealedExe(rig.packages_dir, own_version())
    assert_false(Bool(plain.digest(HK, RUNS)))

    var observer = observer_with(
        rig.manager.copy(),
        rig.process.copy(),
        rig.packages_dir,
        own_version(),
        OwnService(String(MAIN_UNIT), binary_dir(rig.state)),
    )
    rig.manager.set(String(MAIN_UNIT), ActiveState.ACTIVE, Optional[UInt32](PID))
    rig.process.set(PID, UInt64(41), ExeStat(UInt64(1), Int64(2), Int64(3)), digest.copy())
    var found = observe(observer, rig.packages_dir, binary_dir(rig.state), own_version(), name(HK))
    assert_true(Bool(found), "hostkeeper is observed")
    var seen = found.value().copy()
    assert_true(seen.state == ServiceState.live(), String(seen.state))
    assert_false(Bool(seen.reason_token()))
    assert_true(seen.version == VersionView.recorded(String(RUNS), True), String(seen.version))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
