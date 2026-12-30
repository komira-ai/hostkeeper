# =============================================================================
# sel_tables.mojo -- the tables the SEL decoder reads an entry by.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/sel_tables.rs: the sensor types of IPMI 2.0 table 42-3, each with the part of the
# machine it is (`HardwareComponent`) and the sensor-specific offsets docs/design/host-health-alerts.md section 3.1 names, each
# offset with the words `ipmitool` prints for it (the record's `raw`), the words a person reads (its `message`), its `code`,
# its severity and what it is (`Kind`); the threshold offsets of table 42-2 and the generic discrete states of table 42-2's
# event types 0x02 to 0x0C. An entry of a type or offset none of these knows is kept as `info` by the decoder, never dropped.
#
# Deviations from the Rust:
#   * The tables are text, one row to a line, as the Rust's are one offset to a line (`#[rustfmt::skip]`): a lookup reads the
#     row it wants (`sensor_type`, `sensor_offset`, `threshold`, `generic`), where the Rust walks `const` slices. Mojo has no
#     `const` table of strings and structs; the rows are the Rust's, field for field (`<type>|<offset>|<text>|<phrase>|<code>|
#     <severity>|<kind>`, severity `i`, `w` or `c`, kind `e` (event), `c` (condition) or `r` (corrected); a threshold is
#     `<text>|<lower>|<level>|<outward>`, level `n`, `c` or `r`).
#   * `SensorType` carries no list of offsets: `sensor_offset(code, offset)` is its `offset`.
#   * `Kind`, `Level` and the offsets are structs with `Debug` text; the tables are not exported.
# =============================================================================

from hostkeeper_proto.host_health import HardwareComponent, HardwareSeverity

comptime SENSOR_TYPES = """01|Temperature|thermal
02|Voltage|power
03|Current|power
04|Fan|thermal
05|Physical Security|board
06|Platform Security|board
07|Processor|cpu
08|Power Supply|power
09|Power Unit|power
0a|Cooling Device|thermal
0b|Other|board
0c|Memory|memory
0d|Drive Slot / Bay|disk
0e|POST Memory Resize|memory
0f|System Firmware Progress|board
10|Event Logging Disabled|board
11|Watchdog1|board
12|System Event|board
13|Critical Interrupt|board
14|Button|board
15|Module / Board|board
16|Microcontroller|board
17|Add-in Card|board
18|Chassis|board
19|Chip Set|board
1a|Other FRU|board
1b|Cable / Interconnect|board
1c|Terminator|board
1d|System Boot Initiated|board
1e|Boot Error|board
1f|OS Boot|board
20|OS Critical Stop|board
21|Slot / Connector|board
22|System ACPI Power State|board
23|Watchdog2|board
24|Platform Alert|board
25|Entity Presence|board
26|Monitor ASIC|board
27|LAN|board
28|Management Subsys Health|board
29|Battery|board
2a|Session Audit|board
2b|Version Change|board
2c|FRU State|board
"""
"""The sensor types this decoder names, IPMI 2.0 table 42-3: `<code>|<name as ipmitool prints it>|<part>`."""

comptime OFFSETS = """0c|0|Correctable ECC|corrected ECC errors|memory_corrected|i|r
0c|1|Uncorrectable ECC|Uncorrectable ECC error|memory_uncorrectable|c|e
0c|2|Parity|Memory parity error|memory_parity|c|e
0c|3|Memory Scrub Failed|Memory scrub failed|memory_scrub_failed|c|e
0c|4|Memory Device Disabled|Memory device disabled|memory_disabled|c|c
0c|5|Correctable ECC logging limit reached|Corrected ECC error logging limit reached|memory_corrected_limit|w|c
0c|6|Presence Detected|Memory module present|memory_present|i|c
0c|7|Configuration Error|Memory configuration error|memory_config_error|w|c
0c|8|Spare|Memory spare in use|memory_spare|w|c
0c|9|Throttled|Memory throttled|memory_throttled|w|c
0c|10|Critical Overtemperature|Memory critically over temperature|memory_overtemperature|c|c
07|0|IERR|Processor internal error (IERR)|cpu_ierr|c|e
07|1|Thermal Trip|Processor thermal trip|cpu_thermal_trip|c|e
07|2|FRB1/BIST failure|Processor self-test failure (FRB1)|cpu_bist_failed|c|e
07|3|FRB2/Hang in POST failure|Processor hang in POST (FRB2)|cpu_post_hang|c|e
07|4|FRB3/Processor Startup/Init failure|Processor start-up failure (FRB3)|cpu_startup_failed|c|e
07|5|Configuration Error|Processor configuration error|cpu_config_error|w|c
07|6|SM BIOS Uncorrectable CPU-complex Error|Uncorrectable CPU complex error|cpu_complex_error|c|e
07|7|Presence detected|Processor present|cpu_present|i|c
07|8|Disabled|Processor disabled|cpu_disabled|c|c
07|9|Terminator presence detected|Processor terminator present|cpu_terminator|i|c
07|10|Throttled|Processor throttled|cpu_throttled|w|c
07|11|Uncorrectable machine check exception|Uncorrectable machine check|cpu_machine_check|c|e
07|12|Correctable machine check error|corrected machine checks|cpu_corrected_mce|i|r
08|0|Presence detected|Power supply present|power_supply_present|i|c
08|1|Failure detected|Power supply failure|power_supply_failed|c|c
08|2|Predictive failure|Power supply predicts failure|power_supply_predictive|w|c
08|3|Power Supply AC lost|Power supply input lost|power_supply_ac_lost|c|c
08|4|AC lost or out-of-range|Power supply input lost or out of range|power_supply_ac_lost|c|c
08|5|AC out-of-range, but present|Power supply input out of range|power_supply_ac_range|w|c
08|6|Config Error|Power supply configuration error|power_supply_config|w|c
09|0|Power off/down|Power off|power_off|i|c
09|1|Power cycle|Power cycle|power_cycle|i|e
09|2|240VA power down|240VA power down|power_240va_down|w|e
09|3|Interlock power down|Interlock power down|power_interlock_down|w|e
09|4|AC lost|Power input lost|power_ac_lost|c|c
09|5|Soft-power control failure|Soft power control failure|power_soft_failed|w|e
09|6|Failure detected|Power unit failure|power_unit_failed|c|c
09|7|Predictive failure|Power unit predicts failure|power_unit_predictive|w|c
0d|0|Drive Present|Drive present|drive_present|i|c
0d|1|Drive Fault|Drive fault|drive_fault|w|c
0d|2|Predictive Failure|Drive predicts failure|drive_predictive|w|c
0f|0|System Firmware Error|Firmware error during POST|post_error|w|e
0f|1|System Firmware Hang|Firmware hang during POST|post_hang|w|e
0f|2|System Firmware Progress|Firmware progress|post_progress|i|e
10|0|Correctable memory error logging disabled|Corrected memory error logging disabled|memory_logging_disabled|w|c
10|1|Event Type Logging Disabled|Event logging disabled for a type|sel_type_disabled|i|c
10|2|Log area reset/cleared|Event log cleared|sel_cleared|i|e
10|3|All Event Logging Disabled|All event logging disabled|sel_disabled|w|c
10|4|Log full|Event log full|sel_full|w|c
10|5|Log almost full|Event log almost full|sel_almost_full|i|c
11|0|BIOS Reset|BIOS watchdog reset|watchdog|w|e
11|1|OS Reset|OS watchdog reset|watchdog|w|e
11|2|OS Shut Down|OS watchdog shut down|watchdog|w|e
11|3|OS Power Down|OS watchdog power down|watchdog|w|e
11|4|OS Power Cycle|OS watchdog power cycle|watchdog|w|e
11|5|OS NMI/Diag Interrupt|OS watchdog NMI|watchdog|w|e
11|6|OS Expired|OS watchdog expired|watchdog|w|e
11|7|OS pre-timeout Interrupt|OS watchdog pre-timeout interrupt|watchdog|w|e
12|0|System Reconfigured|System reconfigured|system_reconfigured|i|e
12|1|OEM System boot event|System boot|system_boot|i|e
12|2|Undetermined system hardware failure|Undetermined hardware failure|hardware_failure|w|e
12|3|Entry added to auxiliary log|Entry added to the auxiliary log|aux_log_entry|i|e
12|4|PEF Action|Event filter action|pef_action|i|e
12|5|Timestamp Clock Sync|Clock synchronised|clock_sync|i|e
13|0|NMI/Diag Interrupt|NMI or diagnostic interrupt|nmi|w|e
13|1|Bus Timeout|Bus timeout|bus_timeout|w|e
13|2|I/O Channel check NMI|I/O channel check NMI|io_channel_check|c|e
13|3|Software NMI|Software NMI|software_nmi|w|e
13|4|PCI PERR|PCI parity error|pci_perr|c|e
13|5|PCI SERR|PCI system error|pci_serr|c|e
13|6|EISA failsafe timeout|EISA fail-safe timeout|eisa_timeout|w|e
13|7|Bus Correctable error|corrected bus errors|bus_corrected|i|r
13|8|Bus Uncorrectable error|Uncorrectable bus error|bus_uncorrectable|c|e
13|9|Fatal NMI|Fatal NMI|fatal_nmi|c|e
13|10|Bus Fatal Error|Fatal bus error|bus_fatal|c|e
13|11|Bus Degraded|Bus degraded|bus_degraded|w|c
1d|0|Initiated by power up|Boot by power up|system_boot|i|e
1d|1|Initiated by hard reset|Boot by hard reset|system_boot|i|e
1d|2|Initiated by warm reset|Boot by warm reset|system_boot|i|e
1d|3|User requested PXE boot|Network boot requested|system_boot|i|e
1d|4|Automatic boot to diagnostic|Boot to diagnostics|system_boot|i|e
1d|5|OS initiated hard reset|Hard reset by the OS|system_boot|i|e
1d|6|OS initiated warm reset|Warm reset by the OS|system_boot|i|e
1d|7|System Restart|System restart|system_boot|i|e
20|0|Stop during OS load/init|OS critical stop while loading|os_critical_stop|c|e
20|1|Run-time stop|OS critical stop at run time|os_critical_stop|c|e
20|2|OS graceful stop|OS graceful stop|os_graceful_stop|i|e
20|3|OS graceful shutdown|OS graceful shutdown|os_graceful_shutdown|i|e
20|4|PEF initiated soft shutdown|Soft shutdown by the event filter|pef_soft_shutdown|i|e
20|5|Agent not responding|Platform agent not responding|os_agent_silent|w|e
23|0|Timer expired|Watchdog timer expired|watchdog|w|e
23|1|Hard reset|Watchdog hard reset|watchdog|w|e
23|2|Power down|Watchdog power down|watchdog|w|e
23|3|Power cycle|Watchdog power cycle|watchdog|w|e
23|8|Timer interrupt|Watchdog pre-timeout interrupt|watchdog|w|e
"""
"""The sensor-specific offsets of the sensor types that have them, IPMI 2.0 table 42-3."""

comptime THRESHOLDS = """Lower Non-critical going low|1|n|1
Lower Non-critical going high|1|n|0
Lower Critical going low|1|c|1
Lower Critical going high|1|c|0
Lower Non-recoverable going low|1|r|1
Lower Non-recoverable going high|1|r|0
Upper Non-critical going low|0|n|0
Upper Non-critical going high|0|n|1
Upper Critical going low|0|c|0
Upper Critical going high|0|c|1
Upper Non-recoverable going low|0|r|0
Upper Non-recoverable going high|0|r|1
"""
"""The threshold offsets 0x00 to 0x0B, in order (IPMI 2.0 table 42-2, event type 0x01)."""

comptime GENERIC = """02|Transition to Idle|Transition to Active|Transition to Busy
03|State Deasserted|State Asserted
04|Predictive Failure Deasserted|Predictive Failure Asserted
05|Limit Not Exceeded|Limit Exceeded
06|Performance Met|Performance Lags
07|Transition to OK|Transition to Non-critical from OK|Transition to Critical from less severe|Transition to Non-recoverable from less severe|Transition to Non-critical from more severe|Transition to Critical from Non-recoverable|Transition to Non-recoverable|Monitor|Informational
08|Device Absent|Device Present
09|Device Disabled|Device Enabled
0a|Transition to Running|Transition to In Test|Transition to Power Off|Transition to On Line|Transition to Off Line|Transition to Off Duty|Transition to Degraded|Transition to Power Save|Install Error
0b|Fully Redundant|Redundancy Lost|Redundancy Degraded|Non-Redundant: Sufficient from Redundant|Non-Redundant: Sufficient from Insufficient|Non-Redundant: Insufficient Resources|Redundancy Degraded from Fully Redundant|Redundancy Degraded from Non-redundant
0c|D0 Power State|D1 Power State|D2 Power State|D3 Power State
"""
"""The states of the generic discrete event types 0x02 to 0x0C, by event type then offset, as `ipmitool sel list` prints them."""

comptime THRESHOLD_COUNT: Int = 12
"""How many threshold offsets there are: 0x00 to 0x0B."""


struct Kind(Equatable, ImplicitlyCopyable, Movable, Writable):
    """What an entry of an offset is."""

    comptime EVENT = Kind(0)
    """It happened: an uncorrectable error, a thermal trip, a boot."""
    comptime CONDITION = Kind(1)
    """A condition began, which a later deassertion of the same sensor and offset ends: a failed power supply, a disabled
    memory device, a sensor past its threshold."""
    comptime CORRECTED = Kind(2)
    """A corrected error, counted per subject and hour into one `info` record (docs/design/host-health-alerts.md section
    2.1)."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """Rust's `Debug` text: `Event`, `Condition` or `Corrected`."""
        if self.kind == 0:
            writer.write("Event")
        elif self.kind == 1:
            writer.write("Condition")
        else:
            writer.write("Corrected")


struct Level(Equatable, ImplicitlyCopyable, Movable, Writable):
    """How far past normal a threshold is."""

    comptime NON_CRITICAL = Level(0)
    comptime CRITICAL = Level(1)
    comptime NON_RECOVERABLE = Level(2)

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """Rust's `Debug` text: `NonCritical`, `Critical` or `NonRecoverable`."""
        if self.kind == 0:
            writer.write("NonCritical")
        elif self.kind == 1:
            writer.write("Critical")
        else:
            writer.write("NonRecoverable")


struct Offset(Copyable, Movable):
    """One sensor-specific offset of a sensor type."""

    var offset: Int
    """The offset (the low nibble of event data 1)."""
    var text: String
    """What `ipmitool sel list` prints for it."""
    var phrase: String
    """What a person reads, before ` on <subject>`; for a `Kind.CORRECTED` offset the plural the hour's count is told in
    (`corrected ECC errors`)."""
    var code: String
    """The record's `code`."""
    var severity: HardwareSeverity
    var kind: Kind

    def __init__(
        out self,
        offset: Int,
        text: String,
        phrase: String,
        code: String,
        severity: HardwareSeverity,
        kind: Kind,
    ):
        self.offset = offset
        self.text = text.copy()
        self.phrase = phrase.copy()
        self.code = code.copy()
        self.severity = severity.copy()
        self.kind = kind


struct SensorType(Copyable, Movable):
    """One sensor type of IPMI 2.0 table 42-3."""

    var code: UInt8
    var name: String
    """Its name as `ipmitool` prints it."""
    var component: HardwareComponent

    def __init__(out self, code: UInt8, name: String, component: HardwareComponent):
        self.code = code
        self.name = name.copy()
        self.component = component.copy()


struct Threshold(Copyable, Movable):
    """One threshold offset (IPMI 2.0 table 42-2, event type 0x01)."""

    var text: String
    """What `ipmitool sel list` prints for it."""
    var lower: Bool
    """A lower threshold (false: an upper one)."""
    var level: Level
    var outward: Bool
    """Whether it is the crossing away from normal (lower going low, upper going high)."""

    def __init__(out self, text: String, lower: Bool, level: Level, outward: Bool):
        self.text = text.copy()
        self.lower = lower
        self.level = level
        self.outward = outward


def hex_pad(value: UInt64, width: Int) -> String:
    """`value` in lower-case hexadecimal, at least `width` digits wide, as Rust's `{:0width$x}`."""
    var digits = "0123456789abcdef"
    var d = digits.as_bytes()
    var rev = List[UInt8]()
    var rest = value
    while rest > 0:
        rev.append(d[Int(rest & 0xF)])
        rest = rest >> 4
    while len(rev) < width:
        rev.append(UInt8(ord("0")))
    var out = List[UInt8]()
    for i in range(len(rev)):
        out.append(rev[len(rev) - 1 - i])
    return String(unsafe_from_utf8=Span(out))


def _component(name: String) -> HardwareComponent:
    if name == "memory":
        return HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_MEMORY)
    if name == "cpu":
        return HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_CPU)
    if name == "disk":
        return HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_DISK)
    if name == "thermal":
        return HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_THERMAL)
    if name == "power":
        return HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_POWER)
    return HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_BOARD)


def _severity(letter: String) -> HardwareSeverity:
    if letter == "c":
        return HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_CRITICAL)
    if letter == "w":
        return HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_WARNING)
    return HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_INFO)


def _kind(letter: String) -> Kind:
    if letter == "c":
        return Kind.CONDITION
    if letter == "r":
        return Kind.CORRECTED
    return Kind.EVENT


def _level(letter: String) -> Level:
    if letter == "c":
        return Level.CRITICAL
    if letter == "r":
        return Level.NON_RECOVERABLE
    return Level.NON_CRITICAL


def sensor_type(code: UInt8) -> Optional[SensorType]:
    """The sensor type `code`, when this table names it."""
    var prefix = hex_pad(UInt64(code), 2) + "|"
    var table = String(SENSOR_TYPES)
    for line in table.split("\n"):
        if line.startswith(prefix):
            var parts = line.split("|")
            return Optional[SensorType](SensorType(code, String(parts[1]), _component(String(parts[2]))))
    return Optional[SensorType]()


def sensor_offset(code: UInt8, offset: UInt8) -> Optional[Offset]:
    """The sensor-specific offset `offset` of the sensor type `code`, when this table knows it."""
    var prefix = hex_pad(UInt64(code), 2) + "|" + String(Int(offset)) + "|"
    var table = String(OFFSETS)
    for line in table.split("\n"):
        if line.startswith(prefix):
            var parts = line.split("|")
            return Optional[Offset](
                Offset(
                    Int(offset),
                    String(parts[2]),
                    String(parts[3]),
                    String(parts[4]),
                    _severity(String(parts[5])),
                    _kind(String(parts[6])),
                )
            )
    return Optional[Offset]()


def threshold(offset: Int) -> Optional[Threshold]:
    """The threshold offset `offset` (0x00 to 0x0B), when this table has it."""
    if offset < 0 or offset >= THRESHOLD_COUNT:
        return Optional[Threshold]()
    var table = String(THRESHOLDS)
    var lines = table.split("\n")
    var parts = lines[offset].split("|")
    return Optional[Threshold](
        Threshold(String(parts[0]), parts[1] == "1", _level(String(parts[2])), parts[3] == "1")
    )


def generic(event_type: UInt8, offset: UInt8) -> Optional[String]:
    """The generic discrete state of event type `event_type` at `offset`, when the table names it."""
    var prefix = hex_pad(UInt64(event_type), 2) + "|"
    var table = String(GENERIC)
    for line in table.split("\n"):
        if line.startswith(prefix):
            var parts = line.split("|")
            if Int(offset) + 1 < len(parts):
                return Optional[String](String(parts[Int(offset) + 1]))
            return Optional[String]()
    return Optional[String]()
