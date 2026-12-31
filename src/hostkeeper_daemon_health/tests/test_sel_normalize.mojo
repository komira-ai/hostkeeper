# =============================================================================
# test_sel_normalize.mojo -- the records a `SelReader` makes of each kind of SEL entry, compared whole: the incident's fixture,
# whose uncorrectable error on DIMM D1 is the Linux record of section 2.2 of docs/design/host-health-alerts.md byte for byte, and
# the kinds fixture, one entry of each kind the decoder knows or keeps.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/sel_normalize_tests.rs, whole (2 tests):
# the_incident_entry_gives_the_record_of_section_2_2_byte_for_byte and each_kind_of_entry_is_normalized_whole.
# Not ported: none (the keeper's own assertion, that the critical record is the first it sends, is the keeper's).
#
# Where the Mojo differs from the Rust: a record is compared by its twelve fields written as one line (`describe`), and the
# expected rows are checked one by one, the id of the assertion a row ends given as its number (0: none); the mark's open
# conditions are its `open_ids`, in the order of their keys.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.host_health import HardwareEvent

from hostkeeper_daemon_health.sel_source import POLL_SECS
from hostkeeper_daemon_health.testing_ipmi_bmc import (
    ASSERTED,
    BOARD,
    CPU,
    CRITICAL,
    DEASSERTED,
    EVENT,
    INCIDENT_BOOT,
    INCIDENT_ERASED,
    INCIDENT_READ,
    INFO,
    KINDS_BOOT,
    KINDS_ERASED,
    KINDS_SEL_FILE,
    KINDS_T,
    INCIDENT_SEL_FILE,
    MEMORY,
    NAMES_SDR_FILE,
    POWER,
    THERMAL,
    WARNING,
    FakeBmc,
    Rig,
    describe,
    read_fixture,
    sel_record,
)


def _id(n: Int, erased: UInt32) -> String:
    """`sel:<4 hex digits>@<erase time>`."""
    var digits = String()
    var alphabet = "0123456789abcdef"
    for shift in [12, 8, 4, 0]:
        digits += String(alphabet[byte = (n >> shift) & 15])
    return "sel:" + digits + "@" + String(erased)


def _want(
    got: HardwareEvent,
    n: Int,
    time: UInt64,
    before: Bool,
    component: Int,
    subject: String,
    severity: Int,
    state: Int,
    code: String,
    message: String,
    raw: String,
    ends: Int,
) raises:
    """Asserts `got` is the record of the entry `n` the row says."""
    var about = String() if ends == 0 else _id(ends, KINDS_ERASED)
    var want = sel_record(_id(n, KINDS_ERASED), time, before, component, subject, severity, state, code, message, raw, about)
    assert_equal(describe(got), describe(want))


# Proves the incident's entry decoded into the record of docs/design/host-health-alerts.md section 2.2, less what the coordinator
# adds: its id of record id and erase time, its time, `of_previous_boot` (it is before the boot it is read in), `memory`, `DIMM D1`
# named by the SDR, `critical`, `memory_uncorrectable`, its message and its raw line byte for byte. Catches the two corrected errors
# of the hour before not counted into one `info` record, and the boot entry not kept.
def test_the_incident_entry_gives_the_record_of_section_2_2_byte_for_byte() raises:
    var bmc = FakeBmc.holding(read_fixture(INCIDENT_SEL_FILE), INCIDENT_ERASED, read_fixture(NAMES_SDR_FILE))
    var rig = Rig.new("sel-incident", bmc, INCIDENT_BOOT)
    assert_equal(rig.poll(INCIDENT_READ), POLL_SECS)
    var held = rig.held()
    assert_equal(len(held), 3)
    assert_equal(
        describe(held[0]),
        describe(
            sel_record(
                "sel:01a4@1790000000", 1_795_662_012, True, MEMORY, "DIMM D1", CRITICAL, EVENT,
                "memory_uncorrectable", "Uncorrectable ECC error on DIMM D1",
                "01a4 | 11/26/2026 | 03:00:12 | Memory #0x53 DIMM_D1 | Uncorrectable ECC | Asserted", "",
            )
        ),
    )
    assert_equal(
        describe(held[1]),
        describe(
            sel_record(
                "sel:01a5@1790000000", 1_795_662_080, True, BOARD, "System Boot Initiated #0x73", INFO, EVENT,
                "system_boot", "Boot by power up on System Boot Initiated #0x73",
                "01a5 | 11/26/2026 | 03:01:20 | System Boot Initiated #0x73 | Initiated by power up | Asserted", "",
            )
        ),
    )
    assert_equal(
        describe(held[2]),
        describe(
            sel_record(
                "sel:01a2@1790000000", 1_795_660_867, True, MEMORY, "DIMM D1", INFO, EVENT,
                "memory_corrected", "2 corrected ECC errors on DIMM D1 in the hour",
                "01a3 | 11/26/2026 | 02:58:30 | Memory #0x53 DIMM_D1 | Correctable ECC | Asserted", "",
            )
        ),
    )
    assert_equal(rig.state(), "ok")


# Proves an entry of section 3.1's sensor types, or of the kinds the decoder keeps as `info`, is normalized into the part, subject,
# severity, state, code, message and raw line of its table, and none is dropped: memory disabled, a processor's IERR, thermal trip
# and machine check, a power supply's failure and its deassertion (`about` the failure), a fan and a temperature past each threshold
# and back, OEM entries with and without a time, a cleared log, a pre-init time, an unknown sensor type, an OS critical stop, a
# watchdog reset, a generic discrete state, a sensor whose SDR name is not ASCII, offsets past the tables, and corrected errors
# counted per subject and hour (with a known hour and with none). `of_previous_boot` is set for the entries before the boot (15
# seconds in) and for no entry whose time is not known. The conditions not deasserted stay open in the mark, by sensor and offset; a
# threshold crossed back toward normal (a lower one going high) is an `info` event, which opens none. Catches an entry normalized
# into another part, subject, severity, state, code, message or raw line than its table's, or dropped.
def test_each_kind_of_entry_is_normalized_whole() raises:
    var bmc = FakeBmc.holding(read_fixture(KINDS_SEL_FILE), KINDS_ERASED, read_fixture(NAMES_SDR_FILE))
    var rig = Rig.new("sel-kinds", bmc, KINDS_BOOT)
    assert_equal(rig.poll(INCIDENT_READ), POLL_SECS)
    var held = rig.held()
    assert_equal(len(held), 29)
    _want(held[0], 0x10, KINDS_T + 0, True, MEMORY, "DIMM D1", CRITICAL, ASSERTED, "memory_disabled", "Memory device disabled on DIMM D1", "0010 | 11/25/2026 | 10:00:00 | Memory #0x53 DIMM_D1 | Memory Device Disabled | Asserted", 0)
    _want(held[1], 0x11, KINDS_T + 1, True, CPU, "CPU1 Status", CRITICAL, EVENT, "cpu_ierr", "Processor internal error (IERR) on CPU1 Status", "0011 | 11/25/2026 | 10:00:01 | Processor #0x31 CPU1 Status | IERR | Asserted", 0)
    _want(held[2], 0x12, KINDS_T + 2, True, CPU, "CPU1 Status", CRITICAL, EVENT, "cpu_thermal_trip", "Processor thermal trip on CPU1 Status", "0012 | 11/25/2026 | 10:00:02 | Processor #0x31 CPU1 Status | Thermal Trip | Asserted", 0)
    _want(held[3], 0x13, KINDS_T + 3, True, CPU, "CPU1 Status", CRITICAL, EVENT, "cpu_machine_check", "Uncorrectable machine check on CPU1 Status", "0013 | 11/25/2026 | 10:00:03 | Processor #0x31 CPU1 Status | Uncorrectable machine check exception | Asserted", 0)
    _want(held[4], 0x14, KINDS_T + 4, True, POWER, "PSU2 Status", CRITICAL, ASSERTED, "power_supply_failed", "Power supply failure on PSU2 Status", "0014 | 11/25/2026 | 10:00:04 | Power Supply #0x62 PSU2 Status | Failure detected | Asserted", 0)
    _want(held[5], 0x15, KINDS_T + 5, True, POWER, "PSU2 Status", INFO, DEASSERTED, "power_supply_failed", "Ended: Power supply failure on PSU2 Status", "0015 | 11/25/2026 | 10:00:05 | Power Supply #0x62 PSU2 Status | Failure detected | Deasserted", 0x14)
    _want(held[6], 0x16, KINDS_T + 6, True, THERMAL, "FAN3", WARNING, ASSERTED, "fan_threshold", "Fan below its lower critical threshold on FAN3", "0016 | 11/25/2026 | 10:00:06 | Fan #0x41 FAN3 | Lower Critical going low | Asserted", 0)
    _want(held[7], 0x17, KINDS_T + 7, True, THERMAL, "CPU1 Temp", WARNING, ASSERTED, "thermal_critical", "Temperature above its upper critical threshold on CPU1 Temp", "0017 | 11/25/2026 | 10:00:07 | Temperature #0x30 CPU1 Temp | Upper Critical going high | Asserted", 0)
    _want(held[8], 0x18, KINDS_T + 8, True, THERMAL, "CPU1 Temp", INFO, DEASSERTED, "thermal_critical", "Ended: Temperature above its upper critical threshold on CPU1 Temp", "0018 | 11/25/2026 | 10:00:08 | Temperature #0x30 CPU1 Temp | Upper Critical going high | Deasserted", 0x17)
    _want(held[9], 0x19, KINDS_T + 9, True, THERMAL, "CPU1 Temp", WARNING, ASSERTED, "thermal_threshold", "Temperature above its upper non-critical threshold on CPU1 Temp", "0019 | 11/25/2026 | 10:00:09 | Temperature #0x30 CPU1 Temp | Upper Non-critical going high | Asserted", 0)
    _want(held[10], 0x1a, KINDS_T + 10, True, BOARD, "board", INFO, EVENT, "bmc_oem", "OEM record of type 0xc1 in the BMC's log", "001a | 11/25/2026 | 10:00:10 | OEM record 0xc1 | 570100deadbeef0102", 0)
    _want(held[11], 0x1b, 0, False, BOARD, "board", INFO, EVENT, "bmc_oem", "OEM record of type 0xe0 in the BMC's log", "001b | OEM record 0xe0 | 303132333435363738393a3b3c", 0)
    _want(held[12], 0x1c, KINDS_T + 12, True, BOARD, "Event Logging Disabled #0x72", INFO, EVENT, "sel_cleared", "Event log cleared on Event Logging Disabled #0x72", "001c | 11/25/2026 | 10:00:12 | Event Logging Disabled #0x72 | Log area reset/cleared | Asserted", 0)
    _want(held[13], 0x1d, 0, False, BOARD, "System Boot Initiated #0x73", INFO, EVENT, "system_boot", "Boot by power up on System Boot Initiated #0x73", "001d | Pre-Init | 0000004660 | System Boot Initiated #0x73 | Initiated by power up | Asserted", 0)
    _want(held[14], 0x1e, KINDS_T + 14, True, BOARD, "Sensor type 0xc5 #0x90", INFO, EVENT, "bmc_event", "Sensor type 0xc5 event (offset 0x03) on Sensor type 0xc5 #0x90", "001e | 11/25/2026 | 10:00:14 | Sensor type 0xc5 #0x90 | Sensor-specific offset 0x03 | Asserted", 0)
    _want(held[15], 0x1f, KINDS_T + 15, False, BOARD, "OS Critical Stop #0x74", CRITICAL, EVENT, "os_critical_stop", "OS critical stop at run time on OS Critical Stop #0x74", "001f | 11/25/2026 | 10:00:15 | OS Critical Stop #0x74 | Run-time stop | Asserted", 0)
    _want(held[16], 0x20, KINDS_T + 16, False, BOARD, "Watchdog2 #0x75", WARNING, EVENT, "watchdog", "Watchdog hard reset on Watchdog2 #0x75", "0020 | 11/25/2026 | 10:00:16 | Watchdog2 #0x75 | Hard reset | Asserted", 0)
    _want(held[17], 0x21, KINDS_T + 17, False, POWER, "Power Supply #0x63", INFO, EVENT, "bmc_event", "Power Supply: Redundancy Lost on Power Supply #0x63", "0021 | 11/25/2026 | 10:00:17 | Power Supply #0x63 | Redundancy Lost | Asserted", 0)
    _want(held[18], 0x22, KINDS_T + 18, False, MEMORY, "Memory #0x54", CRITICAL, EVENT, "memory_uncorrectable", "Uncorrectable ECC error on Memory #0x54", "0022 | 11/25/2026 | 10:00:18 | Memory #0x54 | Uncorrectable ECC | Asserted", 0)
    _want(held[19], 0x27, KINDS_T + 23, False, MEMORY, "DIMM D1", INFO, EVENT, "bmc_event", "Memory event (type 0x75, offset 0x02) on DIMM D1", "0027 | 11/25/2026 | 10:00:23 | Memory #0x53 DIMM_D1 | Event type 0x75 offset 0x02 | Asserted", 0)
    _want(held[20], 0x28, KINDS_T + 24, False, POWER, "Power Supply #0x63", INFO, EVENT, "bmc_event", "Power Supply: Generic event 0x0b offset 0x0e on Power Supply #0x63", "0028 | 11/25/2026 | 10:00:24 | Power Supply #0x63 | Generic event 0x0b offset 0x0e | Asserted", 0)
    _want(held[21], 0x29, KINDS_T + 25, False, THERMAL, "FAN3", WARNING, ASSERTED, "fan_threshold", "Fan below its lower non-recoverable threshold on FAN3", "0029 | 11/25/2026 | 10:00:25 | Fan #0x41 FAN3 | Lower Non-recoverable going low | Asserted", 0)
    _want(held[22], 0x2a, KINDS_T + 26, False, THERMAL, "FAN3", WARNING, ASSERTED, "fan_threshold", "Fan above its upper critical threshold on FAN3", "002a | 11/25/2026 | 10:00:26 | Fan #0x41 FAN3 | Upper Critical going high | Asserted", 0)
    _want(held[23], 0x2b, KINDS_T + 27, False, THERMAL, "FAN3", WARNING, ASSERTED, "fan_threshold", "Fan below its lower non-critical threshold on FAN3", "002b | 11/25/2026 | 10:00:27 | Fan #0x41 FAN3 | Lower Non-critical going low | Asserted", 0)
    _want(held[24], 0x2c, KINDS_T + 28, False, POWER, "Voltage #0x80", INFO, EVENT, "bmc_threshold", "Voltage crossed its lower critical threshold back on Voltage #0x80", "002c | 11/25/2026 | 10:00:28 | Voltage #0x80 | Lower Critical going high | Asserted", 0)
    _want(held[25], 0x2d, KINDS_T + 29, False, POWER, "Voltage #0x80", INFO, ASSERTED, "bmc_threshold", "Voltage threshold event (offset 0x0c) on Voltage #0x80", "002d | 11/25/2026 | 10:00:29 | Voltage #0x80 | Threshold offset 0x0c | Asserted", 0)
    _want(held[26], 0x2e, KINDS_T + 30, False, MEMORY, "DIMM D1", INFO, EVENT, "bmc_event", "Memory event (offset 0x0f) on DIMM D1", "002e | 11/25/2026 | 10:00:30 | Memory #0x53 DIMM_D1 | Sensor-specific offset 0x0f | Asserted", 0)
    _want(held[27], 0x26, 0, False, CPU, "CPU1 Status", INFO, EVENT, "cpu_corrected_mce", "1 corrected machine check on CPU1 Status", "0026 | Unspecified | Unspecified | Processor #0x31 CPU1 Status | Correctable machine check error | Asserted", 0)
    _want(held[28], 0x23, KINDS_T + 19, False, MEMORY, "DIMM D1", INFO, EVENT, "memory_corrected", "3 corrected ECC errors on DIMM D1 in the hour", "0025 | 11/25/2026 | 10:00:21 | Memory #0x53 DIMM_D1 | Correctable ECC | Asserted", 0)
    var mark = rig.mark()
    assert_true(mark.last_id == Optional[UInt16](0x2E))
    assert_equal(Int(mark.entries), 31)
    assert_equal(mark.added, KINDS_ERASED + 1)
    assert_equal(mark.erased, KINDS_ERASED)
    assert_equal(len(mark.corrected), 0, "the corrected errors are all told")
    var still_open = List[String]()
    for n in [0x19, 0x2B, 0x16, 0x29, 0x2A, 0x10, 0x2D]:
        still_open.append(_id(n, KINDS_ERASED))
    assert_equal(len(mark.open_ids), len(still_open))
    for i in range(len(still_open)):
        assert_equal(mark.open_ids[i], still_open[i], "the conditions not deasserted, by sensor and offset")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
