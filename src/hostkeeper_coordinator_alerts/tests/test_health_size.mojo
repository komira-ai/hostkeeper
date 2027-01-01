# =============================================================================
# test_health_size.mojo -- a health is at most 4096 bytes encoded, whatever its fields hold (health_bounds.mojo).
# =============================================================================
#
# Ports `the_whole_is_held_to_4096_bytes_encoded` of crates/hostkeeper-proto/tests/additions_host_health_bounds.rs.
#
# Differences: the lengths are komira's `proto_codec`'s (it writes a memory device's empty size, which prost leaves out: a device of a
# k-byte locator is k + 6 bytes here, k + 4 there), so the test finds the devices that make the health exactly 4096 bytes by
# measuring, where the Rust computes them.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from proto_codec import encode_proto

from hostkeeper_proto.host_health import Baseline, HostHealth, MemoryDevice

from hostkeeper_coordinator_alerts.health_bounds import (
    HealthError,
    MAX_HEALTH_BYTES,
    MAX_LOCATOR,
    MAX_MEMORY_DEVICES,
    MAX_SOURCE,
    MAX_SOURCE_REASON,
    MAX_SOURCES,
    check_health,
)
from hostkeeper_coordinator_alerts.testing_health import fullest, repeat

from hostkeeper_proto.host_health import SourceState, SourceStatus


def _with_devices(lengths: List[Int]) -> HostHealth:
    """The fullest health with a memory device of each of the locator lengths `lengths`."""
    var health = fullest()
    var baseline = health.baseline.value().copy()
    for i in range(len(lengths)):
        baseline.memory_devices.append(MemoryDevice(repeat("l", lengths[i]), 0))
    health.baseline = Optional[Baseline](baseline^)
    return health^


def _joined(base: List[Int], dropped: Int, first: Int, second: Int) -> List[Int]:
    """`base` less its last `dropped`, then the locator lengths `first` and `second`, the second when it is not negative."""
    var out = List[Int]()
    for i in range(len(base) - dropped):
        out.append(base[i])
    out.append(first)
    if second >= 0:
        out.append(second)
    return out^


def _size(health: HostHealth) raises -> Int:
    return len(encode_proto(health))


def _refusal(health: HostHealth) raises -> HealthError:
    try:
        check_health(health)
    except e:
        return e^
    raise Error("a health that keeps every bound")


# Proves: 6 records, 32 memory devices and 12 sources at their bounds come to more than 4096 bytes, and are refused with their length; a
# health of exactly 4096 bytes is taken, and one of 4097 refused with its length.
# Catches: the 4096 bytes not held when every field keeps its bound, or held one byte short.
def test_the_whole_is_held_to_4096_bytes_encoded() raises:
    var every = fullest()
    var baseline = every.baseline.value().copy()
    for _ in range(MAX_MEMORY_DEVICES):
        baseline.memory_devices.append(MemoryDevice(repeat("l", MAX_LOCATOR), 0))
    every.baseline = Optional[Baseline](baseline^)
    for _ in range(MAX_SOURCES):
        every.sources.append(
            SourceState(
                repeat("s", MAX_SOURCE), SourceStatus(SourceStatus.SOURCE_STATUS_UNREADABLE), repeat("r", MAX_SOURCE_REASON)
            )
        )
    var size = _size(every)
    assert_true(size > MAX_HEALTH_BYTES)
    assert_equal(_refusal(every), HealthError.too_large(size))

    # The most full devices that fit, and then one or two that make the health exactly 4096 bytes (one full device fewer when the
    # two cannot).
    var full = List[Int]()
    while len(full) < MAX_MEMORY_DEVICES - 2 and _size(_with_devices(_joined(full, 0, MAX_LOCATOR, -1))) <= MAX_HEALTH_BYTES:
        full.append(MAX_LOCATOR)
    var exact = List[Int]()
    var found = False
    for dropped in range(3):
        for first in range(MAX_LOCATOR + 1):
            for second in range(MAX_LOCATOR + 1):
                var tried = _joined(full, dropped, first, second)
                if _size(_with_devices(tried)) == MAX_HEALTH_BYTES:
                    exact = tried^
                    found = True
                    break
            if found:
                break
        if found:
            break
    assert_true(found)
    assert_true(len(exact) <= MAX_MEMORY_DEVICES)
    var taken = _with_devices(exact)
    assert_equal(_size(taken), MAX_HEALTH_BYTES)
    check_health(taken)

    var longer = exact.copy()
    for i in range(len(longer)):
        if longer[i] < MAX_LOCATOR:
            longer[i] += 1
            break
    var over = _with_devices(longer)
    assert_equal(_size(over), MAX_HEALTH_BYTES + 1)
    assert_equal(_refusal(over), HealthError.too_large(MAX_HEALTH_BYTES + 1))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
