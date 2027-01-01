# hostkeeper_coordinator_alerts

The coordinator's hardware health, alerts and hardware event log in Mojo: the port of the rows of the Rust crate
`hostkeeper-coordinator` that keep what the hosts report of their hardware and tell an operator of it, step H12 of
[the design page](../../docs/design/mojo-hostkeeper.md). The Rust crate stays the one a release ships; this package is built
and tested beside it. Each name is imported from the module that defines it (`from hostkeeper_coordinator_alerts.<module> import Name`).
What a module does not hold is named in its header ("Not here"): the HTTP and gRPC transport is step H11's, the loops and flags are
step H14's. The `testing_*` modules are test helpers no production module imports; the headings below name the module groups.

A coordinator here is a set of parts a call is given, not a type with fields: a call that reads the hardware log takes the fleet's
`Core` (its clock and its inventory), the enrollment (`EnrolledHosts`) and the log (`HardwareLog`). The log is kept by the database in
production (`PgHardwareLog`) and in memory for a test (`MemoryLog`); the file form the Rust has (`FileLog`) is not ported (Decision D5).
There is no cryptographic code here: an id of a record the coordinator writes is komira's SHA-256 (`crypto`).

Three facts every store shares. A record's id is a prefix and a digest of what the record is about, the same in the Rust and here, so two
coordinators that write the same record make one row. A baseline is kept as one document whose keys are sorted, so two coordinators that keep
the same baseline write the same bytes. An alert's log line carries the alert's token and what it is about, the token of a kind being the one the Rust logs:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_alerts.hardware_log import MemoryLog
from hostkeeper_coordinator_alerts.hardware_record import Query
from hostkeeper_coordinator_alerts.log_records import digest_id
from hostkeeper_coordinator_alerts.testing_hardware import record
from hostkeeper_coordinator_alerts.baseline import HostBaseline
from hostkeeper_coordinator_alerts.baseline_store import MemoryBaselines
from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject, alert_line
from hostkeeper_coordinator_alerts.kind import Kind
var id = digest_id("note", ["alpha"])
assert_equal(id, "note:8ed3f6ad685b959ead7022518e1af76c")
var log = MemoryLog()
var note = record("host-a", id, 100, "host", "info")
log.write([note.copy(), note.copy()])
var held = log.page(Query.of_limit(10))
assert_equal(len(held), 1); assert_equal(held[0].place().token(), "100.host-a." + id)
var store = MemoryBaselines(); var baseline = HostBaseline()
baseline.boot_id = "b1"
store.put("host-a", baseline.copy())
assert_true(store.get("host-a").value() == baseline)
assert_true(not store.get("host-b"))
assert_true(baseline.to_json().startswith('{"boot_first_unix":0,"boot_id":"b1"'))
var halted = Alert(
    Subject.of(Kind.HALT, service="kbf", host="d1", version="2.0"),
    "kbf is halted by d1",
    Said(),
)
assert_equal(
    alert_line(halted),
    'kbf is halted by d1 alert="halt" service=kbf node_id=d1 version=2.0 request_id= other_host_id=',
)
assert_equal(String(Kind.FAILED_CANARY.log_token()), "canary_failed")
```

## Examples by area

Each example below is built and run with the package (`buck2 build //src/hostkeeper_coordinator_alerts:hostkeeper_coordinator_alerts`), with the
parts of a coordinator taken from the `testing_*` modules and the test helpers of the packages this one builds on. What they do not show is what
needs a running PostgreSQL server: `PgHardwareLog`, `PgBaselines` and `PgAlerts` are held to the same contracts as their in-memory counterparts by the
package's tests that start a server (`tests/test_hardware_rows.mojo`, `tests/test_baseline_rows.mojo`, `tests/test_alert_rows.mojo`).
`StoredEnrollment` needs the enrollment's CA fixture, which an example is not given, so `tests/test_enrollment_read.mojo` holds it.

### The hardware event log and the records the coordinator writes

`log_records`: the coordinator writes its own records to a host's log stamped with the host, its machine serial and the time now, cut at a character boundary, and reads them back newest first. `hardware_record` and `hardware_log`: the tokens of a record's component, severity and state, and the `Query` a `Hardware.Log` request becomes (`query_of`). `hardware_calls`: `write_hardware_events` stamps a host's events with the serial of its inventory record and `hardware_log` answers the operator. `hardware_notes`: the note of a put back goes to the host's log. `host_reports`: the reports a host keeps are shown with it and forgotten when it is retired.

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig, caller
from hostkeeper_coordinator_alerts.hardware_log import MemoryLog, MAX_LOG_PAGE, query_of
from hostkeeper_coordinator_alerts.hardware_record import Record, Query, component_token, component_tokens, severity_token, severity_tokens, state_token, state_tokens
from hostkeeper_coordinator_alerts.log_records import cut, host_records, stamp_own, write_own_records
from hostkeeper_coordinator_alerts.testing_hardware import host, record, request, event, health, Faulty
from hostkeeper_proto.host_health import HardwareComponent, HardwareEventState, HardwareSeverity, HardwareEvent
from hostkeeper_coordinator_groups.claims import Claims
from hostkeeper_coordinator_groups.seams import EnrolledHost
from hostkeeper_coordinator_groups.testing_inventory import record as inventory_record, blank_host
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_alerts.hardware_calls import hardware_log, machine_serial, machine_serial_in, write_hardware_events
from hostkeeper_wire import HostId
from hostkeeper_coordinator_maintenance.maintenance_operator import PutBackNote
from hostkeeper_coordinator_alerts.hardware_notes import log_notes, record_of
from hostkeeper_coordinator_alerts.host_health import HealthReports
from hostkeeper_coordinator_alerts.testing_alerts import health_in
from proto_codec import encode_proto
from hostkeeper_proto.agent import FullDiskAccess, ProbeStep, RemoteLoginProbe, SerialConsoleReport
from hostkeeper_coordinator_alerts.host_reports import HostReports, forget_host, show_reports
from hostkeeper_coordinator_alerts.host_show import empty_heartbeat, ensure_heartbeat
assert_equal(cut("abc", 10), "abc")
assert_equal(cut("aéb", 2), "a")
assert_equal(cut("aéb", 3), "aé")
var rig = GroupsRig()
rig.unix.set(1_800_000_007)
var log = MemoryLog()
var mine: List[Record] = [record("another", "own:1", 100, "host", "info"), record("another", "own:2", 200, "host", "info")]
var stamped = stamp_own(mine, host("d1"), "SN-1", 5)
assert_equal(stamped[0].host_id, "d1")
assert_equal(stamped[0].machine_serial, "SN-1")
assert_equal(stamped[0].observed_unix, 5)
write_own_records(rig.c.core, FakeEnrolled(), log, host("d1"), mine)
var held = host_records(log, host("d1"))
assert_equal(len(held), 2); assert_equal(held[0].event_id, "own:2")
assert_equal(held[1].event_id, "own:1")
assert_equal(held[0].observed_unix, 1_800_000_007)
assert_equal(len(host_records(log, host("d2"))), 0)
rig.unix.set(1_800_000_100)
write_own_records(rig.c.core, FakeEnrolled(), log, host("d1"), mine)
assert_equal(len(host_records(log, host("d1"))), 2)
assert_equal(host_records(log, host("d1"))[1].observed_unix, 1_800_000_007)
assert_equal(component_token(HardwareComponent.HARDWARE_COMPONENT_MEMORY), "memory"); assert_equal(component_token(9), "unspecified")
assert_equal(len(component_tokens()), HardwareComponent.HARDWARE_COMPONENT_HOST + 1)
assert_equal(severity_token(HardwareSeverity.HARDWARE_SEVERITY_CRITICAL), "critical"); assert_equal(severity_token(4), "unspecified")
assert_equal(len(severity_tokens()), HardwareSeverity.HARDWARE_SEVERITY_CRITICAL + 1)
assert_equal(state_token(HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED), "asserted"); assert_equal(state_token(4), "unspecified")
assert_equal(len(state_tokens()), HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED + 1)
var asked = request()
asked.severity = HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_WARNING)
asked.limit = 7
var query = query_of(asked)
assert_true(Bool(query))
assert_equal(query.value().limit, 7)
assert_equal(query.value().severities, ["warning", "critical"])
assert_equal(query_of(request()).value(), Query.of_limit(MAX_LOG_PAGE))
var bad = request()
bad.page_token = "not a token"
assert_true(not query_of(bad))
var rig3 = GroupsRig()
rig3.unix.set(1_800_000_000)
var open = rig3.c.core.ops.open_change(Write.BEFORE_MEMORY)
open.state.inventory.append(inventory_record("host-a", List[String](), String(), "C02XYZ"))
_ = rig3.c.core.ops.land(open^, AuditEntry.new("test", "seed"))
var enrolled = FakeEnrolled()
var host_a = EnrolledHost("host-a", "web", String())
host_a.claims = Claims(List[String](), String(), "c02xyz")
enrolled.enroll_host(host_a^)
enrolled.enroll("host-b", "web", String())
assert_equal(machine_serial(rig3.c.core, enrolled, host("host-a")), "C02XYZ")
assert_equal(machine_serial(rig3.c.core, enrolled, host("host-b")), "")
assert_equal(machine_serial_in(enrolled, rig3.c.core.ops.state().inventory, host("host-a")), "C02XYZ")
var log3 = MemoryLog()
var events: List[HardwareEvent] = [event("sel:01")]
write_hardware_events(rig3.c.core, enrolled, log3, host("host-a"), health(events^))
var answered = hardware_log(caller(), log3, request())
assert_equal(len(answered.records), 1); assert_equal(answered.records[0].host_id, "host-a")
assert_equal(answered.records[0].machine_serial, "C02XYZ")
assert_equal(answered.records[0].event.value().event_id, "sel:01")
assert_equal(answered.next_page_token, "")
var rig4 = GroupsRig()
rig4.unix.set(1_800_000_000)
var reports = HealthReports()
reports.note(HostId.parse("h1"), health_in("b9"))
var log4 = Faulty()
var notes = log_notes(rig4.c.core, FakeEnrolled(), log4, reports)
assert_equal(notes.boot_id_of(HostId.parse("h1")), "b9")
assert_equal(notes.boot_id_of(HostId.parse("h2")), "")
var note = PutBackNote("h1", "note:1", 1_799_999_990, "b9", "replaced DIMM D1", "put_back run-1", "alice")
var noted = record_of(note)
assert_equal(noted.event_id, "note:1")
assert_equal(noted.message, "replaced DIMM D1")
assert_equal(noted.machine_serial, "")
notes.write_note(HostId.parse("h1"), note.copy())
var held4 = host_records(log4, HostId.parse("h1"))
assert_equal(len(held4), 1); assert_equal(held4[0].by, "alice")
assert_equal(held4[0].boot_id, "b9")
assert_equal(held4[0].observed_unix, 1_800_000_000)
var reports5 = HostReports()
reports5.health.note(host("s1"), health(List[HardwareEvent]()))
reports5.serial_console.note(host("s1"), SerialConsoleReport("ttyS0", "applied", String()))
reports5.full_disk_access.note(host("s1"), FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_GRANTED))
reports5.remote_login_probes.note(host("s1"), RemoteLoginProbe(1, List[ProbeStep]()))
var shown = blank_host("s1")
show_reports(reports5, host("s1"), shown)
assert_true(Bool(shown.heartbeat.value().serial_console))
assert_true(Bool(shown.heartbeat.value().remote_login_probe))
assert_equal(Int(shown.full_disk_access.value), FullDiskAccess.FULL_DISK_ACCESS_GRANTED)
forget_host(reports5, host("s1"))
var gone = blank_host("s1")
show_reports(reports5, host("s1"), gone)
assert_equal(encode_proto(gone), encode_proto(blank_host("s1")))
var bare = blank_host("s2")
ensure_heartbeat(bare)
assert_equal(encode_proto(bare.heartbeat.value()), encode_proto(empty_heartbeat()))
```

### The bounds of a host's health

A health a host reports is refused when it breaks a bound, and the error names the first one broken in the words the Rust uses; a service's health facts are bounded too, and the sources a Linux host and a Mac are expected to have are listed:

```mojo
from std.testing import assert_equal
from hostkeeper_proto.host_health import HardwareEvent
from hostkeeper_coordinator_fleet.testing import service_beat
from hostkeeper_coordinator_alerts.health_bounds import HealthError, MAX_BOOT_ID, MAX_HEALTH_REASON, check_health, check_service, expected_linux_sources, expected_mac_sources
from hostkeeper_coordinator_alerts.testing_hardware import event, health
from hostkeeper_coordinator_alerts.testing_health import incident, repeat
check_health(incident())
var over = incident()
over.boot_id = repeat("0", MAX_BOOT_ID + 1)
var refused = String()
try:
    check_health(over)
except why:
    assert_equal(why, HealthError.too_long("boot_id", MAX_BOOT_ID + 1, MAX_BOOT_ID))
    refused = String(why)
assert_equal(refused, "boot_id is " + String(MAX_BOOT_ID + 1) + " bytes, more than " + String(MAX_BOOT_ID))
var nameless: List[HardwareEvent] = [event("")]
try:
    check_health(health(nameless^))
except why:
    assert_equal(String(why), "events.event_id is empty")
check_service(service_beat("js-agent", Optional[String]()))
var wordy = service_beat("js-agent", Optional[String]())
wordy.health_reason = Optional[String](repeat("r", MAX_HEALTH_REASON + 1))
try:
    check_service(wordy)
except why:
    assert_equal(String(why), "health_reason is 65 bytes, more than 64")
assert_equal(expected_linux_sources(), ["sel", "rasdaemon", "smart", "journal"]); assert_equal(expected_mac_sources(), ["panic", "diskutil", "thermal", "system_profiler"])
```

### Capacity baselines

`baseline_judge`: the judge compares what a host reports with the marks it held, its arithmetic saturating at the ends of 64 bits, a shortage told in GiB to a tenth. `baseline_store`: a baseline is judged and kept over a store (a short boot once it lasts), `rebaseline_capacity` makes the last report the baseline, `BaselinesOver` is the seam the groups read installed memory through, and `is_mac` and `in_maintenance_turn` tell the judge what a host is:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_coordinator_alerts.baseline import Open
from hostkeeper_coordinator_alerts.baseline_judge import count_differs, ended_record, gib, judge, saturating_add, saturating_mul, saturating_sub, under_installed
from hostkeeper_coordinator_alerts.testing_baseline import NOW, capacity, AFTER, BEFORE, INSTALLED, Turn, hear_as, health, rig_at_now, seed_run, two_open
from hostkeeper_coordinator_alerts.testing_judge import HOST_KIB, confirmed, report
from hostkeeper_wire import Platform
from hostkeeper_coordinator_store.maintenance_runs import Step
from hostkeeper_coordinator_groups.testing import FakeEnrolled
from hostkeeper_coordinator_alerts.baseline_store import BaselinesOver, MemoryBaselines, in_maintenance_turn, is_mac, judge_health, rebaseline_capacity, set_installed_memory
from hostkeeper_coordinator_alerts.hardware_log import MemoryLog
from hostkeeper_coordinator_alerts.log_records import host_records
from hostkeeper_coordinator_alerts.testing_hardware import host
var prev = confirmed(capacity(HOST_KIB))
var fewer = capacity(HOST_KIB)
fewer.cpus_present = 63
var judged = judge(prev, report(fewer), NOW)
assert_equal(len(judged.records), 1); assert_equal(judged.records[0].code, "capacity_short")
assert_equal(judged.records[0].state, "asserted")
assert_equal(judged.records[0].message, "CPUs: 63 present, was 64")
assert_equal(judged.next.boot_id, "b1")
assert_equal(len(judge(prev, report(capacity(HOST_KIB)), NOW).records), 0)
var ended = ended_record(Open("memory", "memory", "baseline:x"), "b1", NOW)
assert_equal(ended.state, "deasserted")
assert_equal(ended.about, "baseline:x")
assert_equal(ended.message, "Capacity restored: memory")
var most: UInt64 = 18446744073709551615
assert_equal(saturating_add(most, 1), most); assert_equal(saturating_sub(3, 5), 0); assert_equal(saturating_mul(most, 2), most)
assert_true(under_installed(19_922_943, UInt64(20) << 30)); assert_true(not under_installed(19_922_944, UInt64(20) << 30))
assert_true(count_differs(15, 16)); assert_true(not count_differs(16, 16))
assert_equal(gib(1_048_576 + 524_288), "1.5")
var rig = rig_at_now()
var store = MemoryBaselines()
var log = MemoryLog()
set_installed_memory(store, "s1", INSTALLED, 16)
judge_health(rig.c.core, FakeEnrolled(), log, store, host("s1"), health("b1", BEFORE))
rig.unix.set(NOW + 3_600)
judge_health(rig.c.core, FakeEnrolled(), log, store, host("s1"), health("b2", AFTER))
assert_equal(len(host_records(log, host("s1"))), 0)
rig.unix.set(NOW + 3_720)
judge_health(rig.c.core, FakeEnrolled(), log, store, host("s1"), health("b2", AFTER))
var written = host_records(log, host("s1"))
assert_equal(len(written), 1); assert_equal(written[0].code, "capacity_short")
assert_equal(len(store.get("s1").value().open), 1)
var over = BaselinesOver(store.copy())
var memories = over.installed_memories()
assert_equal(len(memories), 1); assert_equal(memories[0].bytes, INSTALLED)
over.set_installed_memory("s1", 0, 0)
assert_equal(store.get("s1").value().installed_memory_bytes, 0)
store.put("s2", two_open())
var ids = rebaseline_capacity(rig.c.core, FakeEnrolled(), log, store, host("s2"))
assert_equal(ids, ["baseline:first", "baseline:second"])
assert_true(store.get("s2").value().confirmed)
assert_equal(len(host_records(log, host("s2"))), 2)
hear_as(rig, "m1", Platform.DARWIN_ARM64)
assert_true(is_mac(rig.c.core, host("m1")))
assert_true(not is_mac(rig.c.core, host("nobody")))
seed_run(rig, [Turn("m1", Step.REBOOTING), Turn("l1", Step.DONE)])
assert_true(in_maintenance_turn(rig.c.core, host("m1")))
assert_true(not in_maintenance_turn(rig.c.core, host("l1")))
```

### The health of a heartbeat and the reports a host keeps

`hear_health` writes a heartbeat's health records to the host's log, keeps the health as the host's last and judges its capacity (a daemon that did not announce `host-health-v1` has nothing written); `hear_bmc` keeps a BMC report read by `read` and `ipv4`; the serial console report, the Full Disk Access state and the Remote Login probe are kept when they keep the rules, shown with the host, and a bad one is a dropped fact:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_proto.host_health import HardwareEvent, HostHealth
from hostkeeper_coordinator_fleet.testing import who
from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig
from hostkeeper_coordinator_alerts.baseline_store import MemoryBaselines
from hostkeeper_coordinator_alerts.hardware_log import MemoryLog
from hostkeeper_coordinator_alerts.host_health import HealthReports, hear_health
from hostkeeper_coordinator_alerts.log_records import host_records
from hostkeeper_coordinator_alerts.testing_baseline import rig_at_now
from hostkeeper_coordinator_alerts.testing_hardware import event, health, host
from hostkeeper_proto.agent import BmcReport, FullDiskAccess, ProbeStep, RemoteLoginProbe, SerialConsoleReport
from hostkeeper_coordinator_alerts.bmc_report import FACT as BMC_FACT, HostBmc, NoBmcNotes, hear_bmc, ipv4, read
from hostkeeper_coordinator_alerts.host_show import empty_heartbeat
from proto_codec import encode_proto
from hostkeeper_coordinator_groups.testing_inventory import blank_host
from hostkeeper_coordinator_alerts.full_disk_access import Reported, hear_full_disk_access, known_state, show_full_disk_access
from hostkeeper_coordinator_alerts.remote_login_probe import Probes, hear_remote_login_probe, keeps_rules, show_remote_login_probe
from hostkeeper_coordinator_alerts.serial_console_report import FACT, STATES, SerialConsoleReports, hear_serial_console_report, kept, show_serial_console_report
def step(name: String) -> ProbeStep:
    return ProbeStep(name, List[String](), Optional[Int32](), String(), String(), String(), False)
var rig = rig_at_now()
var store = MemoryBaselines()
var log = MemoryLog()
var reports = HealthReports()
var events: List[HardwareEvent] = [event("sel:01"), event("sel:02")]
var sent = health(events^)
var heard = hear_health(rig.c.core, FakeEnrolled(), log, store, reports, who("s1", "storage"), True, Optional[HostHealth](sent.copy()))
assert_equal(heard, ["sel:01", "sel:02"])
assert_equal(len(host_records(log, host("s1"))), 2)
assert_equal(reports.hosts(), ["s1"])
assert_equal(reports.last(host("s1")).value().boot_id, "b7c1")
assert_equal(store.get("s1").value().boot_id, "b7c1")
var unannounced = hear_health(rig.c.core, FakeEnrolled(), log, store, reports, who("s2", "storage"), False, Optional[HostHealth](sent.copy()))
assert_equal(len(unannounced), 0); assert_equal(len(host_records(log, host("s2"))), 0)
assert_true(not reports.last(host("s2")))
assert_equal(ipv4("192.0.2.12").value()[3], 12)
assert_true(not ipv4("192.0.2")); assert_true(not ipv4("192.0.2.256"))
assert_equal(read(BmcReport("192.0.2.12", "0C-C4-7A-00-00-01")).value(), HostBmc("192.0.2.12", "0c:c4:7a:00:00:01"))
assert_true(not read(BmcReport("0.0.0.0", "0c:c4:7a:00:00:01"))); assert_true(not read(BmcReport("192.0.2.12", "00:00:00:00:00:00")))
var rig2 = GroupsRig()
var notes = NoBmcNotes()
var beat = empty_heartbeat()
beat.bmc = Optional[BmcReport](BmcReport("192.0.2.12", "0c:c4:7a:00:00:01"))
hear_bmc(rig2.c.core, notes, who("s1", "storage"), beat)
assert_equal(rig2.c.core.extras_dropped(String(BMC_FACT)), 0)
beat.bmc = Optional[BmcReport](BmcReport("0.0.0.0", "0c:c4:7a:00:00:01"))
hear_bmc(rig2.c.core, notes, who("s1", "storage"), beat)
assert_equal(rig2.c.core.extras_dropped(String(BMC_FACT)), 1)
var rig3 = GroupsRig()
var node = who("node-07", "daemon")
var id = host("node-07")
assert_true("applied" in STATES())
assert_equal(kept(SerialConsoleReport("ttyS1", "rebooting", String())).value().state, "other")
assert_true(not kept(SerialConsoleReport("ttyUSB0", "applied", String())))
var consoles = SerialConsoleReports()
var beat3 = empty_heartbeat()
beat3.serial_console = Optional[SerialConsoleReport](SerialConsoleReport("ttyS1", "reboot_pending", String()))
hear_serial_console_report(rig3.c.core, consoles, node, beat3)
assert_equal(consoles.report_of(id).value().state, "reboot_pending")
var shown = blank_host("node-07")
show_serial_console_report(consoles, id, shown)
assert_equal(shown.heartbeat.value().serial_console.value().port, "ttyS1")
beat3.serial_console = Optional[SerialConsoleReport](SerialConsoleReport("ttyUSB0", "applied", String()))
hear_serial_console_report(rig3.c.core, consoles, node, beat3)
assert_equal(rig3.c.core.extras_dropped(String(FACT)), 1)
assert_equal(consoles.report_of(id).value().port, "ttyS1")
assert_equal(Int(known_state(FullDiskAccess(99)).value), FullDiskAccess.FULL_DISK_ACCESS_UNSPECIFIED)
var access = Reported()
var mac_beat = empty_heartbeat()
mac_beat.full_disk_access = FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_NOT_GRANTED)
hear_full_disk_access(access, who("m1", "daemon"), mac_beat)
var mac = blank_host("m1")
show_full_disk_access(access, host("m1"), mac)
assert_equal(Int(mac.full_disk_access.value), FullDiskAccess.FULL_DISK_ACCESS_NOT_GRANTED)
mac_beat.full_disk_access = FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_UNSPECIFIED)
hear_full_disk_access(access, who("m1", "daemon"), mac_beat)
assert_equal(len(access.states), 0)
var probe = RemoteLoginProbe(1_700_000_000, [step("remote_login_set_on")])
assert_true(keeps_rules(probe))
assert_true(not keeps_rules(RemoteLoginProbe(0, [step("Bad Name")])))
var probes = Probes()
var probe_beat = empty_heartbeat()
probe_beat.remote_login_probe = Optional[RemoteLoginProbe](probe.copy())
hear_remote_login_probe(rig3.c.core, probes, who("m1", "daemon"), probe_beat)
assert_equal(encode_proto(probes.of(host("m1")).value()), encode_proto(probe))
var probed = blank_host("m1")
show_remote_login_probe(probes, host("m1"), probed)
assert_equal(len(probed.heartbeat.value().remote_login_probe.value().steps), 1)
```

### The alerts of host health

`alerts`: alerts sort by subject with the first of a subject kept, `alert_proto` is what `Alerts.List` answers, `log_alert` writes the error line, and a halt is worded by `halted_by` and `halt_holds`. `health`: a nearly full filesystem and a source not read are alerts a health says by itself. `log_alerts`, `service_alerts` and `cause`: the alerts of a host's log and services from `health_facts`, a service alert linked to the hardware alert that is its likely cause, and `stamp_last_seen`:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_decide.testing import version
from hostkeeper_proto.operator import AlertKind, AlertSeverity
from hostkeeper_wire import Outcome, UpdateResult, HostId
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_alerts.alerts import Alert, Observed, Said, Subject, alert_proto, halt_holds, halted_by, log_alert, sorted_alerts, At
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_proto.host_health import Baseline, FilesystemUse, HardwareEvent, HostHealth, SourceState, SourceStatus
from hostkeeper_coordinator_alerts.health import host_not_monitored, storage_failing, used_percent
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_groups.service_health import MemoryUnhealthy, ServiceReports
from hostkeeper_coordinator_groups.testing import FakeEnrolled
from hostkeeper_coordinator_alerts.cause import link
from hostkeeper_coordinator_alerts.log_alerts import derive as derive_log, health_facts, severity_token, stamp_last_seen
from hostkeeper_coordinator_alerts.service_alerts import derive as derive_services
from hostkeeper_coordinator_alerts.testing_alerts import one_record
from hostkeeper_coordinator_alerts.testing_hardware import record
from hostkeeper_coordinator_alerts.testing_world import NOW, World
from hostkeeper_coordinator_alerts.thresholds import Thresholds
var alerts: List[Alert] = [
    Alert(Subject.of(Kind.SILENT_HOST, host="d2"), "first d2", Said()),
    Alert(Subject.of(Kind.HALT, host="d9"), "halt", Said()),
    Alert(Subject.of(Kind.SILENT_HOST, host="d1"), "d1", Said()),
    Alert(Subject.of(Kind.SILENT_HOST, host="d2"), "second d2", Said()),
]
var sorted = sorted_alerts(alerts^)
var messages = List[String]()
for i in range(len(sorted)):
    messages.append(sorted[i].message.copy())
assert_equal(messages, ["halt", "d1", "first d2"])
var said = Said()
said.reason = "busy"
said.events.append("sel:1")
var alert = Alert(Subject.of(Kind.DUPLICATE_CLAIM_PENDING, host="h", request="q"), "m", said.copy())
var plain = alert_proto(Observed(alert.copy(), 99))
assert_equal(plain.kind.number(), AlertKind.ALERT_KIND_DUPLICATE_CLAIM_PENDING)
assert_equal(plain.severity.number(), AlertSeverity.ALERT_SEVERITY_WARNING)
assert_equal(plain.first_observed_unix, 99)
said.severity = Optional[AlertSeverity](AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL))
var own = alert_proto(Observed(Alert(alert.subject.copy(), "m", said^), 99))
assert_equal(own.severity.number(), AlertSeverity.ALERT_SEVERITY_CRITICAL)
log_alert(alert)
var detail = UpdateResult(version("2.0"), Outcome.FAILED)
detail.detail = Optional[String]('bad "one"')
var hook = Halt("d1", "disk", version("2.0"), Optional[UpdateResult](detail^), HaltOrigin.HOOK)
assert_equal(halted_by(hook), 'd1, check disk ("bad \\"one\\"")')
var operator = Halt("", "operator", version("2.0"), Optional[UpdateResult](), HaltOrigin.OPERATOR)
assert_equal(halted_by(operator), "an operator")
assert_equal(halt_holds(operator, ""), "nothing is ordered for it until an operator clears the halt")
assert_equal(
    halt_holds(hook, " there"),
    "the hosts that reported it are ordered nothing of it there, and no host there is ordered a version it was reported at, until an operator clears the halt",
)
var size: UInt64 = 100_000_000_000
var filesystems: List[FilesystemUse] = [
    FilesystemUse("/", size, size - size // 10_000 * 9_700),
    FilesystemUse("/boot", size, size - size // 10_000 * 9_100),
    FilesystemUse("/data", size, size - size // 10_000 * 5_000),
]
var sources: List[SourceState] = [
    SourceState("smart", SourceStatus(SourceStatus.SOURCE_STATUS_OK), String()),
    SourceState("rasdaemon", SourceStatus(SourceStatus.SOURCE_STATUS_UNSUPPORTED), "no database"),
]
var health = HostHealth(List[HardwareEvent](), Optional[Baseline](), "b1", 0, False, sources^, filesystems^)
var found_full = storage_failing(health)
var full = found_full.take()
assert_equal(len(full), 2); assert_equal(full[0].kind.number(), AlertKind.ALERT_KIND_STORAGE_FAILING)
assert_equal(full[0].severity.number(), AlertSeverity.ALERT_SEVERITY_CRITICAL)
assert_equal(full[0].message, "filesystem / is 97% full: 3000000000 of 100000000000 bytes available")
assert_equal(full[1].severity.number(), AlertSeverity.ALERT_SEVERITY_WARNING)
assert_equal(used_percent(FilesystemUse("/", 3, 1)).value(), 66)
assert_true(not used_percent(FilesystemUse("/", 0, 0)))
var found_lacking = host_not_monitored(health)
var lacking = found_lacking.take()
assert_equal(len(lacking), 1); assert_equal(lacking[0].finding, "not_monitored/rasdaemon")
assert_equal(lacking[0].message, "rasdaemon is not monitored, unsupported: no database")
assert_true(not host_not_monitored(HostHealth(List[HardwareEvent](), Optional[Baseline](), "b1", 0, False, List[SourceState](), List[FilesystemUse]())))
var world = World()
world.hear("d1", 990)
var fault = record("d1", "sel:1", NOW - 100, "memory", "critical")
fault.boot_id = "b1"
fault.of_previous_boot = False
fault.observed_unix = 0
fault.message = "Uncorrectable ECC error on DIMM D1"
world.write("d1", one_record(fault^))
var at = At(1_000, NOW)
var ids: List[HostId] = [HostId.parse("d1")]
var facts = health_facts(world.reports, ServiceReports(), MemoryUnhealthy(), FakeEnrolled(), world.log, False, ids)
var ops = OpsState()
var found = derive_log(ops, facts, at)
found.extend(derive_services(ops, facts, at, Thresholds()))
var sorted3 = sorted_alerts(found^)
link(sorted3, facts, Thresholds().cause_window_secs)
stamp_last_seen(sorted3, world.fleet, at)
assert_true(len(sorted3) >= 1)
var faults = 0
for i3 in range(len(sorted3)):
    if sorted3[i3].subject.kind == Kind.HARDWARE_FAULT:
        faults += 1
        assert_equal(sorted3[i3].message, "d1: Uncorrectable ECC error on DIMM D1")
        assert_equal(sorted3[i3].said.events, ["sel:1"])
assert_equal(faults, 1)
assert_equal(severity_token(AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL)), "critical")
```

### The alerts of the fleet, its groups, its prerequisites, the Xcode store, the enrollment and the hosts of a service

The halts of host groups (`halts_in`), the failed prerequisites, the Xcode store and the fleet's silent and job-refusing hosts are worded from the facts their packages answer; `of_hosts` reads the fleet for a host's failed update (`failed_update`) and its own halt (`host_halt`), and `ago` tells an age in its two largest units:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_coordinator_fleet.silent import SilentUpdate
from hostkeeper_coordinator_groups.placements import RefusingHost
from hostkeeper_coordinator_groups.prerequisites import FEATURE
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupDesired, GroupName, HostGroup, HostGroups, Policy
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_xcode.testing_xcode import release
from hostkeeper_coordinator_xcode.xcode_store import Taken
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeRelease
from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.testing import LEGACY, beat, id, version, kbf_services
from hostkeeper_proto.agent import PrerequisiteState, PrerequisiteStatus, PrerequisitesRefusal, PrerequisitesReport
from hostkeeper_wire import Health, Platform, UpdateResult, Class, LocalHalt, Outcome, Phase, Token, Version
from hostkeeper_coordinator_alerts.alerts import Subject, At
from hostkeeper_coordinator_alerts.fleet_alerts import host_refuses_jobs, silent_while_updating
from hostkeeper_coordinator_alerts.group_alerts import halts_in
from hostkeeper_coordinator_alerts.host_map import HostMap
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.prerequisite_alerts import prerequisite_failures
from hostkeeper_coordinator_alerts.xcode_alerts import version_taken, xcode_release_waiting
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_decide.ordered import SMap
from hostkeeper_coordinator_alerts.failures import ago, of_hosts
var table = OrderedMap[HostGroup]()
_ = table.insert("alpha", HostGroup(["web"], Policy(), 1, "test", 0, OrderedMap[GroupDesired]()))
var groups = HostGroups(table^)
var ops = OpsState()
var marks = ServiceOps()
marks.halt = Optional[Halt](Halt("", "check", version("1.0"), Optional[UpdateResult](), HaltOrigin.OPERATOR))
ops.put_marks_in(Optional[GroupName](GroupName.parse("alpha")), "web", marks^)
var halts = halts_in(ops, groups)
assert_equal(len(halts), 1); assert_equal(
    halts[0].message,
    "web is halted at 1.0 by an operator in host group alpha: nothing is ordered for it there until an operator clears the halt",
)
var fleet = Fleet(0, QUIET_START)
var node = Node("daemon", Platform.LINUX_X86_64, 990)
node.announced.put(String(LEGACY), Health.HEALTHY)
node.features.append(String(FEATURE))
fleet.note_node(id("d1"), node^)
fleet.record_named_in(String(LEGACY), id("d1"), "daemon", beat("1.0"), 990)
var broken = PrerequisiteState("xcode-command-line-tools", PrerequisiteStatus(PrerequisiteStatus.PREREQUISITE_STATUS_FAILED), String(), "pkgutil exited 2", 0, 1, 1_800_000_060)
var reports = HostMap[PrerequisitesReport]()
reports.put("d1", PrerequisitesReport(String(), Optional[PrerequisitesRefusal](), [broken^]))
var failed = prerequisite_failures(fleet, reports)
assert_equal(len(failed), 1); assert_true(failed[0].subject == Subject.of(Kind.PREREQUISITE_FAILED, host="d1"))
assert_equal(version_taken([Taken("27.2", "27B52", "27B53")])[0].subject.version, "27.2")
assert_equal(len(version_taken(List[Taken]())), 0)
var waiting = xcode_release_waiting(Optional[XcodeRelease](release("27.2", "27B52", Channel.RELEASE)))
assert_equal(len(waiting), 1); assert_equal(waiting[0].subject.kind, Kind.XCODE_RELEASE_WAITING)
assert_equal(len(xcode_release_waiting(Optional[XcodeRelease]())), 0)
var silence = silent_while_updating([SilentUpdate("store", "d1", "2.0", 3600, SilentUpdate.REPORTED)])
assert_equal(len(silence), 1); assert_equal(silence[0].subject.kind, Kind.SILENT_WHILE_UPDATING)
assert_true("for 3600 s and its last word was an update of store to 2.0" in silence[0].message)
var refused = host_refuses_jobs([RefusingHost("mac-1", "provider-down", 840, List[String](), 1_800_000_060, 16)])
assert_equal(len(refused), 1); assert_equal(refused[0].subject.kind, Kind.HOST_REFUSES_JOBS)
assert_equal(refused[0].subject.host, "mac-1")
assert_equal(refused[0].said.reason, "provider-down")
var state = FleetState(0, QUIET_START)
for name in ["d1", "d2"]:
    var node = Node("daemon", Platform.LINUX_X86_64, 990)
    node.announced.put(String(LEGACY), Health.HEALTHY)
    state.note_node(id(String(name)), node^)
var failing = beat("1.0")
var report = UpdateResult(version("2.0"), Outcome.FAILED)
report.phase = Optional[Phase](Phase.BEFORE_COMMIT)
report.class_ = Optional[Class](Class.ENVIRONMENT)
report.reason = Token.parse("config_missing")
report.order_try = Optional[UInt64](UInt64(2))
report.detail = Optional[String]("there is no tierstore.toml")
failing.last_update = Optional[UpdateResult](report^)
state.record_named_in(String(LEGACY), id("d1"), "daemon", failing^, 990)
var halted = beat("1.0")
halted.local_halt = Optional[LocalHalt](LocalHalt(Token.parse("tainted"), 3, Optional[UInt64](UInt64(9 * 3_600 + 120))))
state.record_named_in(String(LEGACY), id("d2"), "daemon", halted^, 990)
var wanted = SMap[Version]()
wanted.put(String(LEGACY), version("2.0"))
var found = of_hosts(state, OpsState(), kbf_services(), HostGroups(), wanted, At(1_000, 1_800_001_000))
var failed2 = List[String]()
var stopped = List[String]()
for i in range(len(found)):
    if found[i].subject.kind == Kind.FAILED_UPDATE:
        failed2.append(found[i].message.copy())
    if found[i].subject.kind == Kind.HOST_HALT:
        stopped.append(found[i].message.copy())
assert_equal(len(failed2), 1); assert_true(failed2[0].startswith('d1 failed kbf 2.0: config_missing ("there is no tierstore.toml")'))
assert_equal(len(stopped), 1); assert_true("written 9 h 2 min ago" in stopped[0])
assert_equal(ago(59), "59 s")
assert_equal(ago(3_600), "1 h 0 min")
assert_equal(ago(3 * 86_400 + 5 * 3_600 + 7), "3 d 5 h")
```

### The alerts of the maintenance runs and of the updates due

A host rebooting in its turn is not silent while the turn lasts (`silent_hosts`, `in_turn`); once silent for its group's `return_secs` the turn is stored not back (`rebooting_turns`, `not_back_gone`, `mark_not_back`, `note_not_back`) and `not_back` is its alert. `updates_due` counts the hosts with updates due for each group over `due_facts` and `groups_of_reports`:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_proto.agent_maintenance import MaintenanceStep
from hostkeeper_wire import HostId
from hostkeeper_coordinator_store.maintenance_runs import Step
from hostkeeper_coordinator_maintenance.testing_calls import GROUP, batch_policy, ids, MaintRig, linux, linux_reboot, macos
from hostkeeper_coordinator_maintenance.testing_engine import at_step, scheduled, starts, tell, turn_of
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.turns import in_turn
from hostkeeper_coordinator_alerts.maintenance_alerts import mark_not_back, not_back, not_back_gone, note_not_back, rebooting_turns, silent_hosts
from hostkeeper_coordinator_alerts.updates import due_facts, groups_of_reports, updates_due
var rig = scheduled(batch_policy(1, 0), ids("h1", "h2"))
assert_true(starts(rig, "h1"))
_ = tell(rig, "h1", at_step(MaintenanceStep.MAINTENANCE_STEP_REBOOTING))
assert_true(turn_of(rig, "h1").step == Step.REBOOTING)
ref core = rig.farm.world.rig.c.core
assert_true(in_turn(core.ops.state(), "h1"))
assert_true(not in_turn(core.ops.state(), "h2"))
assert_equal(len(rebooting_turns(core.ops.state())), 1)
var heard = core.fleet_state().fleet.node(HostId.parse("h1")).value().seen
var silent = silent_hosts(core.fleet_state().fleet, core.ops.state(), heard + 1_300, 300)
for i in range(len(silent)):
    assert_true(silent[i].subject.host != "h1")
rig.farm.world.rig.at(heard + 1_199)
assert_equal(len(not_back_gone(core)), 0)
rig.farm.world.rig.at(heard + 1_200)
var gone = not_back_gone(core)
assert_equal(len(gone), 1)
mark_not_back(core, gone)
assert_true(turn_of(rig, "h1").step == Step.NOT_BACK)
assert_equal(len(rebooting_turns(core.ops.state())), 0)
var alerts = not_back(core.ops.state())
assert_equal(len(alerts), 1); assert_equal(alerts[0].subject.kind, Kind.MAINTENANCE_NOT_BACK)
assert_equal(alerts[0].subject.host, "h1")
assert_equal(alerts[0].subject.group, String(GROUP))
note_not_back(core)
assert_equal(len(not_back(core.ops.state())), 1)
var empty = MaintRig()
empty.hear("n1", True, linux())
assert_true(not groups_of_reports(empty.farm.world.rig.c.core, empty.farm.world.enrolled, empty.kept))
var rig2 = MaintRig()
rig2.put_group("major", batch_policy(1, 0, macos_major=True))
rig2.member("major", "m1")
rig2.hear("m1", True, macos())
rig2.put_group("plain", batch_policy(1, 0))
rig2.member("plain", "p1")
rig2.hear("p1", True, linux_reboot())
var held = groups_of_reports(rig2.farm.world.rig.c.core, rig2.farm.world.enrolled, rig2.kept)
assert_equal(held.value().get("m1").value(), "major")
var facts = due_facts(rig2.farm.world.rig.c.core, rig2.farm.world.enrolled, rig2.farm.xcode, rig2.kept)
assert_true(facts.macos_major.contains("major"))
assert_true(not facts.macos_major.contains("plain"))
assert_true(Bool(facts.kept.get(HostId.parse("m1"))))
var due = updates_due(rig2.farm.world.rig.c.core.fleet_state().fleet, facts)
for i2 in range(len(due)):
    assert_equal(due[i2].subject.kind, Kind.UPDATES_DUE)
assert_true(len(due) >= 1)
```

### The facts of the enrollment and every alert at a time

The four things the alerts ask of the enrollment are read once per observation into `EnrollmentFacts` (`enrollment_facts` over an `EnrollmentRead`), and a duplicate claim names the host it collides with (`collides_with`). `derive` makes every alert at a time, one derivation per kind in the Rust's order, sorted by subject; `derive_in` does it over host groups too, and the small derivations can be asked one by one:

```mojo
from std.testing import assert_equal, assert_false, assert_true
from hostkeeper_enrollment.rows import RecordedApproval, RequestView, STATE_DUPLICATE_CLAIM, STATE_PENDING
from hostkeeper_enrollment.names import HostId as EnrolledId, KeyHash
from hostkeeper_enrollment.testing import claims as claims_of
from hostkeeper_wire import HostId, UpdateResult
from hostkeeper_coordinator_alerts.collides import collides_with
from hostkeeper_coordinator_alerts.enrollment_read import NoEnrollment, enrollment_facts
from hostkeeper_coordinator_alerts.testing_observe import FakeEnrollment
from hostkeeper_decide.testing import LEGACY, beat, id, kbf_services, version
from hostkeeper_proto.agent import TrustedRootReason
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_alerts.derivations import abandoned, cert_near_expiry, duplicate_claims, duplicates, failed_canaries, halts, held_on_bad_versions, managed, store_unreachable, trusted_roots, waiting_for_operator
from hostkeeper_coordinator_alerts.derive import derive, derive_in
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.testing_derive import UNIX, at, fleet_of, marked, names, quiet_store, shown, waiting
from hostkeeper_coordinator_alerts.thresholds import Thresholds
def view(key: String, state: Int, machine: String) -> RequestView:
    var key_hash = KeyHash.from_hex(key * 32)
    return RequestView(key_hash.take(), state, claims_of(machine), String(), 1_800_000_000, Optional[EnrolledId](), 0, Optional[EnrolledId](), False, 0, 0)
var unix: UInt64 = 1_800_000_000
var heard: List[HostId] = [HostId.parse("s1")]
var none = NoEnrollment()
assert_equal(len(enrollment_facts(none, heard).waiting), 0)
var store = FakeEnrollment()
store.present = True
store.views.append(view("0a", STATE_DUPLICATE_CLAIM, "machine-1"))
store.views.append(view("0b", STATE_DUPLICATE_CLAIM, "machine-1"))
store.views.append(view("0c", STATE_PENDING, "machine-2"))
var approved = KeyHash.from_hex("01" * 32)
store.approvals.append(RecordedApproval(approved.take(), "s1", "storage", String(), List[String](), False, "operator", unix, "racked", claims_of("machine-1"), False))
store.not_after = unix + 99
store.duplicates.append("s1")
var facts = enrollment_facts(store, heard)
assert_equal(len(facts.waiting), 3); assert_true(facts.waiting[0].duplicate_claim)
assert_equal(facts.waiting[0].other_host.value(), "s1")
assert_false(facts.waiting[2].duplicate_claim)
assert_true(facts.duplicates.contains("s1"))
assert_equal(facts.server_not_after.value(), unix + 99)
assert_equal(store.approvals_read, 1)
assert_equal(collides_with(store.views[0], store.approvals).value(), "s1")
assert_true(not collides_with(store.views[2], store.approvals))
var fleet = fleet_of(names("d1", "d2"), 990)
fleet.note_failed_canary(String(LEGACY), version("2.0"), "d1")
var marks = ServiceOps()
marks.bad.append(version("2.0"))
marks.halt = Optional[Halt](Halt("d1", "disk_full", version("2.0"), Optional[UpdateResult](), HaltOrigin.HOOK))
var ops = marked(marks^)
var enrollment = quiet_store()
_ = enrollment.duplicates.add("d2")
enrollment.waiting.append(waiting("ab", False, Optional[String]()))
enrollment.waiting.append(waiting("cd", True, Optional[String]("db-1")))
var every = derive(fleet, ops, kbf_services(), enrollment, at(1_000), Thresholds())
var again = derive_in(fleet, ops, kbf_services(), HostGroups(), enrollment, at(1_000), Thresholds())
assert_equal(shown(every), shown(again))
var kinds = List[String]()
for i in range(len(every)):
    kinds.append(String(every[i].subject.kind.log_token()))
assert_equal(kinds, ["halt", "waiting_for_operator", "duplicate", "duplicate_claim", "canary_failed"])
var packages = managed(kbf_services(), HostGroups())
assert_true(packages.contains(String(LEGACY)))
assert_equal(len(halts(ops, kbf_services())), 1)
assert_equal(len(waiting_for_operator(enrollment)), 1)
assert_equal(len(duplicates(enrollment)), 1)
assert_equal(len(duplicate_claims(enrollment)), 1)
assert_equal(len(failed_canaries(fleet, ops, packages)), 1)
assert_equal(len(held_on_bad_versions(fleet, ops, packages)), 0)
assert_equal(len(abandoned(ops, packages)), 0)
assert_equal(len(store_unreachable(fleet)), 0)
fleet.fleet.store_lost = True
assert_equal(len(store_unreachable(fleet)), 1)
assert_equal(len(trusted_roots(fleet)), 0)
fleet.note_cert(id("d1"), beat("1.0"), TrustedRootSaid(Optional[UInt64](), TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_MISSING)), UNIX)
assert_equal(len(trusted_roots(fleet)), 1)
assert_equal(len(cert_near_expiry(enrollment, UNIX, 600)), 0)
enrollment.server_not_after = Optional[UInt64](UNIX + 100)
var near = cert_near_expiry(enrollment, UNIX, 600)
assert_equal(len(near), 1); assert_equal(near[0].subject.kind, Kind.CERT_NEAR_EXPIRY)
```

### The book of the alerts, the journal and the observation

`book` and `alert_rows`: each coordinator notes the alerts it finds in a `Book`, logged once when they first appear, and of many coordinators over the rows of `alerts` the one whose insert made a row logs it. `journal`: a host's alerts are written to its log as a raising and, once they end, a clearing. `observe`: an observation finds every alert, notes them in the book, writes the journal and cordons for repair, and `list_alerts` is the operator's `Alerts.List`, refused for any other caller:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_coordinator_alerts.alert_rows import MemoryAlertRows, NoRows, key, logged_alert, observed, rowed_keys
from hostkeeper_coordinator_alerts.alerts import Alert, alert_line, Observed, Said, Subject
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.testing_book import UNIX, service_halt
from hostkeeper_coordinator_alerts.thresholds import Thresholds
from hostkeeper_wire import HostId
from hostkeeper_coordinator_groups.testing import FakeEnrolled, caller
from hostkeeper_coordinator_alerts.journal import journal_alerts, key_of, token_of
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_records import host_records
from hostkeeper_coordinator_alerts.testing_world import NOW, World
from hostkeeper_proto.operator import AlertKind, AlertsRefusal, ListAlertsRequest
from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.testing_farm import halt_web, two_hosts
from hostkeeper_coordinator_alerts.observe import find_alerts, find_alerts_with_facts, list_alerts, observe_alerts
from hostkeeper_coordinator_alerts.testing_observe import Station, of_kind
var halts: List[Alert] = [service_halt("db"), service_halt("web")]
var keys = rowed_keys(halts)
assert_equal(len(keys), 2); assert_equal(keys[0], key(halts[0]))
assert_equal(key(halts[0]).kind, "halt")
assert_equal(key(halts[0]).service, "db")
var rows = MemoryAlertRows()
var logged = List[String]()
var first = observed(Optional[MemoryAlertRows](rows.copy()), halts, 100, logged)
assert_equal(len(first.value()), 2)
assert_equal(first.value()[0].first_unix, 100)
assert_equal(len(logged), 2)
var later = observed(Optional[MemoryAlertRows](rows.copy()), halts, 200, logged)
assert_equal(later.value()[0].first_unix, 100)
assert_equal(len(logged), 2); assert_true(not observed(Optional[MemoryAlertRows](), halts, 300, logged))
logged_alert(halts[0], logged)
assert_equal(len(logged), 3); assert_equal(logged[2], alert_line(halts[0]))
var over_rows = Book[MemoryAlertRows].over(Thresholds(), rows.copy())
assert_equal(over_rows.observe(halts, UNIX)[0].first_unix, 100)
var alone = Book[NoRows](Thresholds())
assert_equal(alone.observe(halts, UNIX)[0].first_unix, UNIX)
assert_equal(len(alone.logged), 2); assert_equal(alone.observe(halts, UNIX + 15)[0].first_unix, UNIX)
assert_equal(len(alone.logged), 2)
var world = World()
var halt = Alert(Subject.of(Kind.HALT, service="kbf", host="d1", version="2.0"), "kbf is halted", Said())
var standing: List[Observed] = [Observed(halt.copy(), NOW - 50)]
journal_alerts(world.rig.c.core, FakeEnrolled(), world.log, standing, world.facts(["d1"]))
var raised = host_records(world.log, HostId.parse("d1"))
assert_equal(len(raised), 1); assert_equal(raised[0].code, "alert_raised")
assert_equal(raised[0].raw, "alert " + key_of(halt))
assert_equal(token_of(raised[0]), "halt")
world.unix(NOW + 30)
journal_alerts(world.rig.c.core, FakeEnrolled(), world.log, standing, world.facts(["d1"]))
assert_equal(len(host_records(world.log, HostId.parse("d1"))), 1)
journal_alerts(world.rig.c.core, FakeEnrolled(), world.log, List[Observed](), world.facts(["d1"]))
var ended = host_records(world.log, HostId.parse("d1"))
assert_equal(len(ended), 2); assert_equal(ended[0].code, "alert_cleared")
var world3 = two_hosts()
halt_web(world3, "a bad disk")
var station = Station()
var book = Book[NoRows](Thresholds())
var seams = world3.group_seams()
var found = find_alerts_with_facts(world3.rig.c.core, world3.enrolled, station.enrollment, station.log, station.unhealthy, station.xcode, seams, station.reads, Thresholds())
assert_equal(found.unix, world3.rig.c.core.ops.unix_now())
var plain = find_alerts(world3.rig.c.core, world3.enrolled, station.enrollment, station.log, station.unhealthy, station.xcode, seams, station.reads, Thresholds())
assert_equal(len(plain[0]), len(found.alerts))
var seen = observe_alerts(book, world3.rig.c.core, world3.enrolled, station.enrollment, station.log, station.unhealthy, station.xcode, seams, station.reads)
assert_equal(len(of_kind(seen, Kind.HALT)), 1)
var listed = list_alerts(book, world3.rig.c.core, world3.enrolled, station.enrollment, station.log, station.unhealthy, station.xcode, seams, station.reads, caller(), ListAlertsRequest())
var halts3 = 0
for i in range(len(listed.alerts)):
    if listed.alerts[i].kind.value == AlertKind.ALERT_KIND_HALT:
        halts3 += 1
assert_equal(halts3, 1)
var refused = 0
try:
    _ = list_alerts(book, world3.rig.c.core, world3.enrolled, station.enrollment, station.log, station.unhealthy, station.xcode, seams, station.reads, Caller.ci(), ListAlertsRequest())
except why:
    refused = why.number
    assert_equal(why.refusal().value, AlertsRefusal.ALERTS_REFUSAL_FORBIDDEN)
assert_equal(refused, AlertsRefusal.ALERTS_REFUSAL_FORBIDDEN)
```

### The repair cordon and the operator's notes

A critical hardware alert cordons its host for repair: `cordon_for_repair` stores one repair run of the coordinator's, audited `maintenance_schedule`, and notes the host's log (`cordons` says which alerts do). An operator acknowledges an alert (`acknowledge_alert`) or rebaselines a host's capacity (`rebaseline_host`), each with its audit entry and its note in the host's log, the notes trimmed and bounded (`notes_of`, `finding_of`, `alert_severity`):

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_proto.host_health import HostHealth
from hostkeeper_proto.operator import AlertSeverity, AlertsRefusal
from hostkeeper_coordinator_maintenance.maintenance_runs import new_id
from hostkeeper_coordinator_store.maintenance_runs import Run
from hostkeeper_coordinator_alerts.alerts import Observed
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.repair import cordon_for_repair, cordons, repair_note, repair_run
from hostkeeper_coordinator_alerts.testing_alerts import facts_of, one_record
from hostkeeper_coordinator_alerts.testing_notes import FINDING, NAMED, NOW, NoteRig, alert_of_kind, host, NOTES, dimm, short_baseline
from hostkeeper_proto.alert_notes import AcknowledgeAlertRequest, RebaselineHostRequest
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_alerts.notes import acknowledge_alert, alert_severity, finding_of, notes_of, rebaseline_host
from hostkeeper_coordinator_alerts.thresholds import Thresholds
var critical = Optional[Int](AlertSeverity.ALERT_SEVERITY_CRITICAL)
var warning = Optional[Int](AlertSeverity.ALERT_SEVERITY_WARNING)
assert_true(cordons(alert_of_kind(Kind.HARDWARE_FAULT, "memory", critical, ["sel:1"])))
assert_true(not cordons(alert_of_kind(Kind.HARDWARE_FAULT, "cpu", warning, ["sel:1"])))
assert_true(not cordons(alert_of_kind(Kind.UNEXPECTED_REBOOT, "host", critical, ["sel:1"])))
var rig = NoteRig()
var fault = alert_of_kind(Kind.HARDWARE_FAULT, "memory", critical, ["sel:1"])
fault.subject.finding = String(FINDING)
var seen: List[Observed] = [Observed(fault.copy(), NOW)]
var facts = facts_of(List[Record](), Optional[HostHealth]())
cordon_for_repair(rig.rig.farm.world.rig.c.core, rig.rig.farm.world.enrolled, rig.station.log, seen, facts)
var id = new_id(List[Run](), NOW)
var held = rig.runs()
assert_equal(len(held), 1); assert_true(held[0] == repair_run(id, host("d1"), "", "repair: " + String(NAMED), NOW))
assert_equal(len(rig.scheduled()), 1)
var note = repair_note(host("d1"), id, fault, NOW, "b7")
assert_equal(note.about, "sel:1")
assert_equal(note.code, "note")
assert_equal(note.raw, "repair " + id + " " + String(NAMED))
assert_equal(len(rig.repair_notes("d1")), 1)
cordon_for_repair(rig.rig.farm.world.rig.c.core, rig.rig.farm.world.enrolled, rig.station.log, seen, facts)
assert_equal(len(rig.runs()), 1)
assert_equal(notes_of("  replaced DIMM D1 \n"), "replaced DIMM D1")
assert_equal(finding_of("memory_uncorrectable/DIMM D1"), "memory_uncorrectable/DIMM D1")
var refused = 0
try:
    _ = notes_of("   ")
except why:
    refused = why.number
assert_equal(refused, AlertsRefusal.ALERTS_REFUSAL_NOTES_REQUIRED)
assert_equal(alert_severity(alert_of_kind(Kind.HARDWARE_FAULT, "memory", Optional[Int](), ["sel:1"])), "warning")
var rig2 = NoteRig()
rig2.write("d1", one_record(dimm("sel:1", NOW - 60, "DIMM D1")))
var seams = rig2.rig.farm.world.group_seams()
var done = acknowledge_alert(rig2.rig.farm.world.rig.c.core, rig2.rig.farm.world.enrolled, rig2.station.enrollment, rig2.station.log, rig2.station.unhealthy, rig2.station.xcode, seams, rig2.station.reads, Thresholds(), caller(), AcknowledgeAlertRequest("d1", String(FINDING), String(NOTES)))
assert_equal(done.entry.value().reason.value(), String(NOTES))
assert_equal(len(rig2.notes()), 1)
rig2.baselines.put("d1", short_baseline())
var rebased = rebaseline_host(rig2.rig.farm.world.rig.c.core, rig2.rig.farm.world.enrolled, rig2.station.log, rig2.baselines, rig2.station.reads, caller(), RebaselineHostRequest("d1", String(NOTES)))
assert_true(Bool(rebased.entry))
assert_true(rig2.baselines.get("d1").value().confirmed)
```

### The small types

The thresholds the flags of the coordinator set (`AlertFlags`), the places of the log, the failures of the stores, the facts of the enrollment and the plain values the observation passes on:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_proto.host_health import HardwareEvent
from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig
from hostkeeper_coordinator_alerts.alert_rows import AlertRowsFailure, Key, Noted
from hostkeeper_coordinator_alerts.alerts import Alert, Subject
from hostkeeper_coordinator_alerts.baseline import Disk, Nic, Slot
from hostkeeper_coordinator_alerts.baseline_judge import Judged, Judgment, judge
from hostkeeper_coordinator_alerts.baseline_store import BaselineFailure, RebaselineError
from hostkeeper_coordinator_alerts.book import Seen
from hostkeeper_coordinator_alerts.enrollment_facts import EnrollmentFacts, Waiting
from hostkeeper_coordinator_alerts.hardware_calls import HardwareRefused, write_hardware_events
from hostkeeper_coordinator_alerts.hardware_log import LogFailure
from hostkeeper_coordinator_alerts.hardware_record import Place
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_alerts import HealthFacts
from hostkeeper_coordinator_alerts.maintenance_alerts import Rebooting
from hostkeeper_coordinator_alerts.observe import Found, Reads
from hostkeeper_coordinator_alerts.testing_baseline import NOW, capacity
from hostkeeper_coordinator_alerts.testing_hardware import Broken, event, health, host
from hostkeeper_coordinator_alerts.testing_judge import HOST_KIB, confirmed
from hostkeeper_coordinator_alerts.thresholds import AlertFlags, Thresholds
from hostkeeper_coordinator_alerts.updates import Due
var flags = AlertFlags()
assert_equal(flags.thresholds(), Thresholds())
assert_true(not flags.refused())
flags.alert_silent_host_secs = 0; assert_true(flags.refused())
assert_equal(Place(100, "host-a", "sel:1").token(), "100.host-a.sel:1")
assert_equal(LogFailure("the disk is gone").why, "the disk is gone"); assert_equal(AlertRowsFailure("no rows").why, "no rows"); assert_equal(BaselineFailure("no baselines").why, "no baselines")
assert_true(RebaselineError.no_baseline() == RebaselineError.no_baseline()); assert_equal(Noted(100, True), Noted(100, True)); assert_equal(Key("halt", "web", "n1").service, "web"); assert_equal(Seen(Subject.of(Kind.HALT), 5).first_unix, 5)
assert_equal(HardwareRefused(4).number, 4); assert_equal(String(HardwareRefused(4)), "refused 4")
var rig = GroupsRig()
var events: List[HardwareEvent] = [event("e1")]
var failure = String()
try:
    write_hardware_events(rig.c.core, FakeEnrolled(), Broken(), host("host-a"), health(events^))
except why:
    failure = String(why)
assert_equal(failure, "the hardware event log could not be written: the disk is gone")
assert_equal(Slot("DIMM D1", 2).locator, "DIMM D1"); assert_equal(Disk("sda", 5, 6).size_bytes, 5); assert_equal(Nic("eno1", 1000).speed_mbps, 1000)
var input = Judged(); input.boot_id = "b1"
var judgment: Judgment = judge(confirmed(capacity(HOST_KIB)), input, NOW)
assert_equal(judgment.next.boot_id, "b1")
var request = Waiting("ab", 5, Optional[String]("d1"), False, Optional[String]())
assert_equal(String(request), "Waiting(ab, posted 5)")
var facts = EnrollmentFacts(); facts.waiting.append(request^)
assert_equal(len(facts.waiting), 1); assert_equal(Rebooting("run-1", "h1", "alpha").run_id, "run-1"); assert_equal(Found(List[Alert](), 5, HealthFacts()).unix, 5); assert_equal(len(Reads().refusing), 0); assert_true(not Due().groups)
```
