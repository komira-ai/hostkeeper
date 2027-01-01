# =============================================================================
# test_alerts_health.mojo -- `storage_failing` of a nearly full filesystem (health.mojo).
# =============================================================================
#
# Ports the seven tests of crates/hostkeeper-coordinator/src/alerts_health_tests.rs: `a_filesystem_97_percent_used_is_critical_and_cordons_nothing`,
# `a_filesystem_91_percent_used_is_a_warning`, `a_filesystem_80_percent_used_raises_nothing`, `each_threshold_is_reached_at_exactly_its_percent`,
# `an_alert_ends_at_the_first_heartbeat_under_its_threshold`, `a_heartbeat_with_no_filesystems_says_nothing` and
# `each_filesystem_is_its_own_alert`. Every one is ported.
#
# Differences: `HealthAlert` answers its kind and severity as the generated enums' numbers.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import Baseline, FilesystemUse, HardwareEvent, HostHealth, SourceState, SourceStatus
from hostkeeper_proto.operator import AlertKind, AlertSeverity

from hostkeeper_coordinator_alerts.health import HealthAlert, storage_failing, used_percent

comptime _SIZE: UInt64 = 100_000_000_000


def _filesystem(mount: String, used: UInt64) -> FilesystemUse:
    """A filesystem mounted at `mount` of 100 GB, `used` hundredths of a percent of it used."""
    return FilesystemUse(mount.copy(), _SIZE, _SIZE - _SIZE // 10_000 * used)


def _got(var found: Optional[List[HealthAlert]]) -> List[HealthAlert]:
    """The alerts `found` holds."""
    return found.take()


def _reporting(var filesystems: List[FilesystemUse]) -> HostHealth:
    """A health that reports `filesystems` and holds no hardware record."""
    return HostHealth(
        List[HardwareEvent](), Optional[Baseline](), "b7c1", 0, False, List[SourceState](), filesystems^
    )


def _one(used: UInt64) -> HostHealth:
    var list = List[FilesystemUse]()
    list.append(_filesystem("/", used))
    return _reporting(list^)


def _critical() -> Int:
    return AlertSeverity.ALERT_SEVERITY_CRITICAL


def _warning() -> Int:
    return AlertSeverity.ALERT_SEVERITY_WARNING


# Proves a filesystem 97% used raises a critical `storage_failing`, which does not cordon the host, and is no hardware record: the
# health it is derived from holds none.
# Catches: a full disk that cordons its host (its jobs drained for a disk to clean), or a critical fullness read as a warning.
def test_a_filesystem_97_percent_used_is_critical_and_cordons_nothing() raises:
    var health = _one(9_700)
    var found = storage_failing(health)
    assert_true(Bool(found))
    var alerts = found.take()
    assert_equal(len(alerts), 1)
    assert_equal(alerts[0].kind.number(), AlertKind.ALERT_KIND_STORAGE_FAILING)
    assert_equal(alerts[0].severity.number(), _critical())
    assert_equal(alerts[0].finding, "filesystem_full//")
    assert_equal(alerts[0].message, "filesystem / is 97% full: 3000000000 of 100000000000 bytes available")
    assert_false(alerts[0].cordons)
    assert_equal(len(health.events), 0)


# Proves a filesystem 91% used raises a warning `storage_failing`, which does not cordon either.
# Catches: a 91% full disk raised as critical, or a warning that cordons its host.
def test_a_filesystem_91_percent_used_is_a_warning() raises:
    var alerts = _got(storage_failing(_one(9_100)))
    assert_equal(len(alerts), 1)
    assert_equal(alerts[0].severity.number(), _warning())
    assert_false(alerts[0].cordons)
    assert_equal(alerts[0].message, "filesystem / is 91% full: 9000000000 of 100000000000 bytes available")


# Proves a filesystem 80% used raises nothing, and a health with it is a word on fullness: no alert, so one raised before ends.
# Catches: an 80% full disk alerted, or a heartbeat that lists a filesystem read as no word on fullness.
def test_a_filesystem_80_percent_used_raises_nothing() raises:
    var found = storage_failing(_one(8_000))
    assert_true(Bool(found))
    assert_equal(len(found.take()), 0)


# Proves the boundaries of the two thresholds: exactly 90% is a warning and just under it nothing; exactly 97% critical and just under
# it a warning; a full filesystem critical.
# Catches: a threshold compared with `>`, or off by a hundredth of a percent.
def test_each_threshold_is_reached_at_exactly_its_percent() raises:
    assert_equal(len(_got(storage_failing(_one(8_999)))), 0)
    assert_equal(_got(storage_failing(_one(9_000)))[0].severity.number(), _warning())
    assert_equal(_got(storage_failing(_one(9_699)))[0].severity.number(), _warning())
    assert_equal(_got(storage_failing(_one(9_700)))[0].severity.number(), _critical())
    assert_equal(_got(storage_failing(_one(10_000)))[0].severity.number(), _critical())


# Proves the alert ends at the first heartbeat under the threshold, with no margin: 90% raises, 89% the heartbeat after says nothing is
# full.
# Catches: an alert kept until the disk is well under its threshold.
def test_an_alert_ends_at_the_first_heartbeat_under_its_threshold() raises:
    assert_equal(len(_got(storage_failing(_one(9_000)))), 1)
    var after = storage_failing(_one(8_900))
    assert_true(Bool(after))
    assert_equal(len(after.take()), 0)


# Proves a heartbeat with no filesystems (a daemon of the release before, which sends none, or a heartbeat that left them out to keep
# its bound) says nothing of fullness: no alert raised, and none to end.
# Catches: a host whose disk is 99% full read as cleared by the heartbeat that left its filesystems out, or an older daemon's host
# alerted.
def test_a_heartbeat_with_no_filesystems_says_nothing() raises:
    assert_false(Bool(storage_failing(_reporting(List[FilesystemUse]()))))
    var sources = List[SourceState]()
    sources.append(SourceState("smart", SourceStatus(SourceStatus.SOURCE_STATUS_OK), String()))
    var older = HostHealth(
        List[HardwareEvent](), Optional[Baseline](), "b7c1", 0, False, sources^, List[FilesystemUse]()
    )
    assert_false(Bool(storage_failing(older)))


# Proves each filesystem is its own alert, by its mount, in the order the health lists them, and those under the threshold none; a
# filesystem of no size, or one whose available bytes say more than its size, is not full.
# Catches: one alert for a host with two full disks, and a division by a size of 0.
def test_each_filesystem_is_its_own_alert() raises:
    var empty = FilesystemUse("/mnt/empty", 0, 0)
    var odd = FilesystemUse("/mnt/odd", 10, 20)
    var list = List[FilesystemUse]()
    list.append(_filesystem("/", 5_000))
    list.append(_filesystem("/var/lib/js-agent", 9_800))
    list.append(empty.copy())
    list.append(odd.copy())
    list.append(_filesystem("/boot/efi", 9_200))
    var alerts = _got(storage_failing(_reporting(list^)))
    assert_equal(len(alerts), 2)
    assert_equal(alerts[0].finding, "filesystem_full//var/lib/js-agent")
    assert_equal(alerts[0].severity.number(), _critical())
    assert_false(alerts[0].cordons)
    assert_equal(alerts[1].finding, "filesystem_full//boot/efi")
    assert_equal(alerts[1].severity.number(), _warning())
    assert_false(alerts[1].cordons)
    assert_false(Bool(used_percent(empty)))
    assert_equal(used_percent(odd).value(), 0)


# Proves: the percent used is exact for the largest filesystem (its size and its bytes near the most a `UInt64` holds), at the
# boundary of 90% of it, and a filesystem that is empty is 0% and a full one 100%.
# Catches: a product of the used bytes by 100 that wraps, which would call a full petabyte disk empty.
def test_the_percent_used_is_exact_for_the_largest_filesystem() raises:
    var size: UInt64 = 18_446_744_073_709_551_615
    assert_equal(used_percent(FilesystemUse("/", size, 0)).value(), 100)
    assert_equal(used_percent(FilesystemUse("/", size, size)).value(), 0)
    assert_equal(used_percent(FilesystemUse("/", size, size - 16_602_069_666_338_596_454)).value(), 90)
    assert_equal(used_percent(FilesystemUse("/", size, size - 16_602_069_666_338_596_453)).value(), 89)
    assert_equal(used_percent(FilesystemUse("/", size, size // 2)).value(), 50)
    assert_equal(used_percent(FilesystemUse("/", 3, 1)).value(), 66)
    assert_equal(used_percent(FilesystemUse("/", 3, 2)).value(), 33)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
