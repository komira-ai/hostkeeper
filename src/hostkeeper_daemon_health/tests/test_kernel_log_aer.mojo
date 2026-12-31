# =============================================================================
# test_kernel_log_aer.mojo -- the AER lines of newer kernels (`AER: <kind> error message received from <device>`, with
# `Correctable` and `Uncorrectable` kinds), read as the older `error received: <device>` lines are.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/kernel_log_aer_tests.rs, whole (2 tests):
# aer_lines_of_newer_kernels_name_the_device_after_from and aer_lines_of_newer_kernels_without_a_device_are_the_ports.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_health.kernel_classify import classify
from hostkeeper_daemon_health.kernel_log import KernelLine
from hostkeeper_proto.host_health import HardwareSeverity
from hostkeeper_daemon_health.testing_kernel import BOOT, BOOT_UNIX


def _line(usec: UInt64, text: String) -> KernelLine:
    return KernelLine(String(BOOT), usec, BOOT_UNIX + usec // 1_000_000, text.copy())


# Proves each kind of the newer wording gives the record of the older one, by the device named after `from`. Catches a newer line
# that is not read, or a `Correctable` line called uncorrected.
def test_aer_lines_of_newer_kernels_name_the_device_after_from() raises:
    var lines = List[KernelLine]()
    lines.append(
        _line(1_000_000, "pcieport 0000:00:1c.0: AER: Correctable error message received from 0000:3b:00.0")
    )
    lines.append(
        _line(
            2_000_000,
            "pcieport 0000:00:01.0: AER: Uncorrectable (Fatal) error message received from 0000:af:00.0",
        )
    )
    lines.append(
        _line(
            3_000_000,
            "pcieport 0000:00:01.0: AER: Uncorrectable (Non-Fatal) error message received from 0000:af:00.1",
        )
    )
    var events = classify(lines, False)
    assert_equal(len(events), 3)
    assert_equal(events[0].code, "pcie_corrected")
    assert_equal(events[0].severity.value, HardwareSeverity.HARDWARE_SEVERITY_INFO)
    assert_equal(events[0].subject, "0000:3b:00.0")
    assert_equal(events[0].message, "Corrected PCIe error on 0000:3b:00.0 (AER)")
    assert_equal(events[1].code, "pcie_fatal")
    assert_equal(events[1].severity.value, HardwareSeverity.HARDWARE_SEVERITY_CRITICAL)
    assert_equal(events[1].subject, "0000:af:00.0")
    assert_equal(events[1].message, "Fatal PCIe error on 0000:af:00.0 (AER)")
    assert_equal(events[2].code, "pcie_uncorrected")
    assert_equal(events[2].severity.value, HardwareSeverity.HARDWARE_SEVERITY_CRITICAL)
    assert_equal(events[2].subject, "0000:af:00.1")
    assert_equal(events[2].message, "Uncorrected PCIe error on 0000:af:00.1 (AER)")


# Proves a newer line that names no device after `from` is the reporting port's. Catches a newer line with no device that is
# dropped or named `pcie`.
def test_aer_lines_of_newer_kernels_without_a_device_are_the_ports() raises:
    var lines = List[KernelLine]()
    lines.append(_line(1_000_000, "pcieport 0000:00:1c.0: AER: Correctable error message received from id=00e0"))
    var records = classify(lines, False)
    assert_equal(len(records), 1)
    assert_equal(records[0].subject, "0000:00:1c.0")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
