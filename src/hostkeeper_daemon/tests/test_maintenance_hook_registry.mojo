# =============================================================================
# test_maintenance_hook_registry.mojo -- the kinds a Linux host's maintenance hook holds: which they are, what the stage of the
# `linux` kind does first, what the `reboot` kind does, and what a daemon whose version is no version cannot check.
# =============================================================================
#
# The port of the Linux half of `the_registry_of_a_platform_holds_its_kinds` of
# crates/hostkeeper-daemon/tests/maintenance_hook_params.rs (the Mac's half is `test_maintenance_hook_host`: a Mac's kinds are `hook_mac_host`'s). The registries are built as the hook builds
# them on a host (`systemd_registry`, `openrc_registry`, `unchecked_registry_at_host`) and are only asked what asks no program: the
# kinds held, the stage's scope refusal (the stage reads the scope of the parameters before it runs a program or reads a file) and the
# `reboot` kind's `prepare`. The check of the kinds' `verify` reads the host and is tested over fakes in `hostkeeper_daemon_maintenance`.
#
# Tests:
#   * test_the_registry_of_a_linux_host_holds_its_kinds: on systemd and on OpenRC the registry holds `linux` and `reboot`, in that
#     order, and no other kind; the `prepare` of `linux` over parameters with no `linux_scope` is deferred `linux_scope_invalid`
#     ("linux_scope 0 is not security or all") and the `prepare` of `reboot` succeeds. Catches a platform's kinds put in the wrong
#     registry, a `linux` stage left a stub, and a `reboot` whose stage answers `unsupported_kind`, which defers every run that
#     includes a restart.
#   * test_the_registry_of_a_mac_holds_macos_xcode_reboot_and_probe: the Mac's registry holds those four kinds in that order and no
#     other; `reboot` and `linux` answer `unsupported_kind` to `prepare`; `xcode` stages an order that names no Xcode as nothing to do (the probe's prepare would look at the host's
#     check directory, so it is not asked here) (the `macos` cutover stops on an order that names no macOS path before it runs a program, the `xcode` prepare has nothing to stage). Catches a Mac given a Linux kind, a `macos` or `xcode` kind left a stub, and a probe that is not held.
#   * test_a_version_that_is_not_a_version_gives_unchecked_kinds: the registry of a daemon whose own version is no version holds the
#     same two kinds, stages the same, and answers `unsupported_kind` to the `verify` of both. Catches a host that cannot be checked
#     made to look checked.
#   * test_the_linux_registry_over_fakes_checks_before_its_kinds_work: `linux_registry_at_host` over a fake service manager and a
#     fake process probe builds the checked registry (holds `linux` and `reboot`, in order) without asking either fake, and its
#     stage's scope refusal and `reboot`'s `prepare` are those of the host's. Catches a registry built over the host's manager when
#     another is given.
#   * test_the_stage_is_built_with_the_lock_wait_it_is_given: `stage_at_host` keeps the seconds of the package manager's lock the
#     hook was given, on both platforms. Catches a lock wait that does not reach the stage (every lock an unattended upgrade holds
#     would fail the run at once).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_observe.fake import FakeProcessProbe, FakeServiceManager

from hostkeeper_daemon.hook_linux_host import (
    linux_registry_at_host,
    openrc_registry,
    stage_at_host,
    systemd_registry,
    unchecked_registry_at_host,
)
from hostkeeper_daemon.hook_mac_host import mac_registry_at_host
from hostkeeper_daemon.platform import HostPlatform
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams
from hostkeeper_daemon_maintenance.hook_registry import KindSet
from hostkeeper_daemon_maintenance.testing_hook import kind_list, params, wires

comptime WAIT: UInt64 = 300
"""The seconds of the package manager's lock the hook is given."""


def _own() -> HostkeeperVersion:
    """The daemon's version: `major.minor.patch`."""
    return HostkeeperVersion(UInt64(0), UInt64(1), UInt64(0))


# The kinds the Linux registries hold no work for.
def _others() -> List[Kind]:
    var kinds = List[Kind]()
    kinds.append(Kind.macos())
    kinds.append(Kind.xcode())
    kinds.append(Kind.probe())
    kinds.append(Kind.repair())
    return kinds^


# The two kinds of a Linux host, in the order a cutover applies them.
def _two() -> List[Kind]:
    var kinds = List[Kind]()
    kinds.append(Kind.linux())
    kinds.append(Kind.reboot())
    return kinds^


# The platforms that run Linux.
def _platforms() -> List[HostPlatform]:
    var platforms = List[HostPlatform]()
    platforms.append(HostPlatform.linux())
    platforms.append(HostPlatform.openrc())
    return platforms^


# The waits for the package manager's lock the tests give.
def _waits() -> List[UInt64]:
    var secs = List[UInt64]()
    secs.append(UInt64(1))
    secs.append(UInt64(300))
    secs.append(UInt64(3600))
    return secs^


# The `prepare` of `kind` over `run` on `registry`: the error it raised, none when it succeeded.
def _prepared[K: KindSet](registry: K, kind: Kind, run: MaintainParams) -> Optional[KindError]:
    try:
        registry.prepare(kind, run)
    except e:
        return Optional[KindError](e.copy())
    return Optional[KindError]()


# The `verify` of `kind` over `run` on `registry`: the error it raised, none when it succeeded.
def _verified[K: KindSet](registry: K, kind: Kind, run: MaintainParams) -> Optional[KindError]:
    try:
        registry.verify(kind, run)
    except e:
        return Optional[KindError](e.copy())
    return Optional[KindError]()


# Checks `registry` holds `linux` and `reboot` and nothing else, in the order a cutover applies them.
def _holds_the_two[K: KindSet](registry: K) raises:
    var kinds = registry.kinds()
    assert_equal(len(kinds), 2)
    assert_true(kinds[0] == Kind.linux())
    assert_true(kinds[1] == Kind.reboot())
    assert_true(registry.holds(Kind.linux()))
    assert_true(registry.holds(Kind.reboot()))
    for other in _others():
        assert_false(registry.holds(other), String(other))


# Checks the stage of the `linux` kind refuses a run with no scope before it runs anything, and that `reboot` prepares.
def _stage_and_reboot[K: KindSet](registry: K) raises:
    var run = params(wires(Kind.linux()))
    var deferred = _prepared(registry, Kind.linux(), run)
    assert_true(Bool(deferred))
    assert_equal(deferred.value(), KindError.deferred("linux_scope_invalid", "linux_scope 0 is not security or all"))
    assert_false(Bool(_prepared(registry, Kind.reboot(), run)))


# Proves a Linux host's registry holds the `linux` and `reboot` kinds and no other, on systemd and on OpenRC: `linux`'s `prepare` is
# the stage, which defers a run with no `linux_scope` ("linux_scope 0 is not security or all") before it runs any program, and
# `reboot`'s `prepare` succeeds and runs nothing. Catches a platform's kinds put in the wrong registry, a `linux` stage left a stub,
# and a `reboot` whose stage answers `unsupported_kind`, which defers every run that includes a restart.
def test_the_registry_of_a_linux_host_holds_its_kinds() raises:
    var systemd = systemd_registry(HostPlatform.linux(), _own(), WAIT)
    _holds_the_two(systemd)
    _stage_and_reboot(systemd)
    var openrc = openrc_registry(HostPlatform.openrc(), _own(), WAIT)
    _holds_the_two(openrc)
    _stage_and_reboot(openrc)


# Proves a build whose version is not `major.minor.patch` cannot check its host: the registry it holds has the two kinds, stages as
# the checked one does, and the `verify` of both answers `unsupported_kind` ("<kind> is not supported on this host"). Catches a host
# that cannot be checked made to look checked.
def test_a_version_that_is_not_a_version_gives_unchecked_kinds() raises:
    for platform in _platforms():
        var unchecked = unchecked_registry_at_host(platform, WAIT)
        _holds_the_two(unchecked)
        _stage_and_reboot(unchecked)
        var run = params(wires(Kind.linux(), Kind.reboot()))
        for kind in _two():
            var refused = _verified(unchecked, kind, run)
            assert_true(Bool(refused), String(kind))
            assert_equal(refused.value(), KindError.unsupported(kind))


# Proves `linux_registry_at_host` builds the checked registry over the manager and the process probe it is given: it is made over
# fakes that were never asked anything, holds `linux` and `reboot` in order, refuses a run with no scope in its stage and prepares
# `reboot`, as the registries of the host's own manager do. Catches a registry built over the host's manager when another is given.
def test_the_linux_registry_over_fakes_checks_before_its_kinds_work() raises:
    var manager = FakeServiceManager()
    var probe = FakeProcessProbe()
    var registry = linux_registry_at_host(
        manager.copy(), probe.copy(), "hostkeeper.service", HostPlatform.linux(), _own(), WAIT
    )
    _holds_the_two(registry)
    _stage_and_reboot(registry)


# Proves the lock wait the hook is given reaches the stage on both platforms: `stage_at_host` over 1, 300 and 3600 seconds keeps
# each. Catches a lock wait that is dropped for the stage's own default, which would fail an install at the first lock an unattended
# upgrade holds.
def test_the_stage_is_built_with_the_lock_wait_it_is_given() raises:
    for platform in _platforms():
        for secs in _waits():
            assert_equal(Int(stage_at_host(platform, secs).lock_wait_secs), Int(secs))


# Proves a Mac's registry holds the `macos`, `xcode`, `reboot` and `probe` kinds and no other, refuses every other kind as unsupported,
# and that `xcode`'s `prepare` runs. Catches a Mac given a Linux kind, or a Mac kind left out of its registry.
def test_the_registry_of_a_mac_holds_macos_xcode_reboot_and_probe() raises:
    var registry = mac_registry_at_host(None)
    var held = List[Kind]()
    held.append(Kind.macos())
    held.append(Kind.xcode())
    held.append(Kind.reboot())
    held.append(Kind.probe())
    assert_equal(registry.kinds(), held)
    var run = params(wires(Kind.macos(), Kind.probe()))
    for kind in Kind.all():
        var is_held = kind == Kind.macos() or kind == Kind.xcode() or kind == Kind.reboot() or kind == Kind.probe()
        assert_equal(registry.holds(kind), is_held, String(kind))
    for kind in kind_list(Kind.reboot(), Kind.linux()):
        var refused = _prepared(registry, kind, run)
        assert_true(Bool(refused), String(kind))
        assert_equal(refused.value(), KindError.unsupported(kind))
    assert_false(Bool(_prepared(registry, Kind.xcode(), run)))
    var macos = Optional[KindError]()
    try:
        _ = registry.cutover(Kind.macos(), run)
    except e:
        macos = Optional[KindError](e.copy())
    assert_true(Bool(macos))
    assert_equal(macos.value().reason, "macos_path_not_built")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
