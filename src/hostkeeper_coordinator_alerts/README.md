# hostkeeper_coordinator_alerts

The coordinator's hardware health, alerts and hardware event log in Mojo: the port of the rows of the Rust crate
`hostkeeper-coordinator` that keep what the hosts report of their hardware and tell an operator of it, step H12 of
[the design page](../../docs/design/mojo-hostkeeper.md). The Rust crate stays the one a release ships; this package is built
and tested beside it. Each name is imported from the module that defines it (`from hostkeeper_coordinator_alerts.<module> import Name`).

This README lists every module group of the package. What it does not hold is named in each module's header ("Not here"): the
HTTP and gRPC transport is step H11's, the loops and flags are step H14's.

- Health bounds: `health_bounds` (`check_health`, `check_service`, `HealthError` with the Rust's texts, every bound of a
  `HostHealth` and of a service's health facts, the sources a Linux host and a Mac are expected to have, and the bounds of a remote
  login probe: `MAX_PROBE_STEPS`, `MAX_PROBE_ARGS`, `MAX_PROBE_TEXT`).
- The hardware event log: `hardware_record` (`Record` and its JSON line in the order of the struct, the tokens of a component, a
  severity and a state, `Place` and its page token, `Query`), `hardware_log` (the `HardwareLog` trait, `MemoryLog`, `HardwareLogError`,
  `query_of`: what a `Hardware.Log` request asks for), `pg_hardware_log` (`PgHardwareLog`: the log as rows of `hardware_events`, over
  the store's Postgres sessions) and `hardware_calls` (`hardware_log`: the operator's `Hardware.Log` call, which raises a
  `HardwareRefused` carrying the number of a `HardwareRefusal`; `write_hardware_events`: a host's records stamped with the host, the
  boot, the time and the machine's serial; `machine_serial`).
- The coordinator's own records: `log_records` (the sources and codes of the records the coordinator writes, `digest_id`, `cut`,
  `write_own_records`, `host_records`).
- Capacity baselines: `baseline` (`HostBaseline`, `Capacity`, `Slot`, `Disk`, `Nic`, `Open`, and the document a baseline is kept as:
  sorted keys, as `serde_json::Value` writes it), `baseline_judge` (`judge`: what a health says against the marks a host held, with the
  Rust's messages, 128-bit and saturating arithmetic), `baseline_store` (`BaselineStore`, `MemoryBaselines`, `BaselinesOver`: the
  groups' `Baselines` seam over a store, `set_installed_memory`, `rebaseline_capacity`, `judge_health`) and `pg_baselines`
  (`PgBaselines`: the baselines as rows of `host_baselines`).
- The health of a heartbeat: `host_health` (`HealthReports`, `hear_health`).
- The kept reports: `bmc_report` (`read`, `hear_bmc` over a `BmcNotes`, which step H11 adapts over the enrollment),
  `serial_console_report`, `full_disk_access`, `remote_login_probe`, and `host_reports` (`HostReports`, `forget_host`: what a retirement
  forgets of a host, `show_reports`). `host_map` and `host_show` are what they are kept in and shown with.
- The alerts of host health: `kind` (`Kind`: the thirty kinds in answer order, their `alert=` tokens, severities and `operator.proto`
  values), `thresholds` (`Thresholds`, `AlertFlags`), `alerts` (`Subject` and its order, `Alert`, `Said`, `At`, `Observed`,
  `sorted_alerts`, `alert_proto`, the `alert=` error line, the words of a halt), `enrollment_facts`, `health` (a nearly full filesystem,
  a source not read), `log_alerts` (`derive` of a host's log and last health, `stamp_last_seen`, `health_facts`), `service_alerts`
  (`service_unhealthy`, `service_crash_loop`), `cause` (`link`: the likely cause of a service alert), `failures` (`failed_update`,
  `host_halt`, `repeated_deferral`), `group_alerts` (the halts of host groups), `prerequisite_alerts`, `turns` (`in_turn`) and `journal`
  (`journal_alerts`: the `alert_raised` and `alert_cleared` records of a host's log).
- The alerts of the maintenance runs, the Xcode store and the fleet's words: `maintenance_alerts` (`halted`, `not_back`, `silent_hosts`:
  the silent hosts a rebooting turn spares, `note_not_back`: the turns stored not back once their group's `return_secs` of silence has
  passed), `updates` (`updates_due`, `Due`, `due_facts`, `groups_of_reports`), `xcode_alerts` (`version_taken`,
  `xcode_release_waiting`) and `fleet_alerts` (`silent_while_updating` and `host_refuses_jobs`: the text of the alerts over the facts
  the fleet's `silent_updates` and the groups' `refusing_hosts` answer).
- Every alert at a time: `derive` and `derive_in` (`derive`: one derivation per kind in the Rust's order over the fleet state, the
  ops state, the services, the host groups and the `EnrollmentFacts`, sorted by subject, the first alert of a subject kept, and a
  service alert linked to the hardware alert that is its likely cause), `derivations` (the small derivations of the halts, the requests
  waiting, the duplicates, the canaries, the holds, the abandoned hosts, the lost database, the trusted roots and the certificate) and
  `collides` (`collides_with`: the host a duplicate claim collides with).
- The book of the alerts: `book` (`Book[R]`: what the last observation found with when each alert was first observed, the alerts
  logged once when they first appear, `observe` and `list_with`, and `logged`, the text of every line it logged since komira's log has
  no capture) and the rows of `alerts` it notes the kinds that have rows in, so that of many coordinators the one whose insert made a
  row logs the alert: `alert_rows` (the `AlertRows` trait, `Key`, `key`, `rowed_keys`, `observed`, `MemoryAlertRows`, `NoRows`) and
  `pg_alerts` (`PgAlerts`, the rows of `alerts` in Postgres).
- The observation: `enrollment_read` (`EnrollmentRead`, the four things the alerts ask of the enrollment; `NoEnrollment`; `StoredEnrollment`, the
  coordinator's `Enrollment` read that way; `enrollment_facts`) and `observe` (`find_alerts_with_facts`, `find_alerts`, `observe_alerts` as
  one tick the caller drives every `OBSERVE_EVERY` seconds: `note_not_back`, the alerts found and noted in the book, the journal; and
  `list_alerts`, `Alerts.List`, which raises `AlertsRefused` over the generated `AlertsRefusal`). `observe_alerts` ends in `cordon_for_repair`.
- The operator's notes and the repair cordon: `repair` (`cordons`, `cordon_for_repair`: a critical hardware alert stores a repair run of the
  coordinator's, audited `maintenance_schedule`, and notes the host's log), `notes` (`acknowledge_alert` and `rebaseline_host`, each with its
  audit entry and its `note` record) and `hardware_notes` (`LogNotes`, the maintenance package's `HardwareNotes` over this package's log, so
  a put back writes its note to the host's hardware event log).
- The test helpers (no production module imports them): `testing_notes` (`NoteRig`, the coordinator of the tests of the notes and the cordon, `FlakyBaselines`), `testing_observe` (`Station`: the parts of a coordinator an observation reads beside its core, `FakeEnrollment`), `testing_book` (the scenarios every store of the alert rows keeps), `testing_alerts` and `testing_world` (the alert derivations' helpers and a coordinator's parts over the fake backend),
  `testing_baseline`, `testing_judge`, `testing_hardware` (the records, the faulty logs and the contract every store of the log keeps, `conformance`) and
  `testing_health` (the incident's health and the fullest one within the bounds).

A coordinator here is a set of parts a call is given, not a type with fields: a call that reads the hardware log takes the fleet's
`Core` (its clock and its inventory), the enrollment (`EnrolledHosts`) and the log (`HardwareLog`). The log is kept by the database in
production (`PgHardwareLog`) and in memory for a test (`MemoryLog`); the file form the Rust has (`FileLog`) is not ported (Decision D5).

There is no cryptographic code here: an id of a record the coordinator writes is komira's SHA-256 (`crypto`).

A record's id is a prefix and a digest of what the record is about, the same in the Rust and here, so two coordinators that write the
same record make one row:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_coordinator_alerts.hardware_log import MemoryLog
from hostkeeper_coordinator_alerts.hardware_record import Query, Record
from hostkeeper_coordinator_alerts.log_records import digest_id

var id = digest_id("note", ["alpha"])
assert_equal(id, "note:8ed3f6ad685b959ead7022518e1af76c")

var log = MemoryLog()
var note = Record()
note.host_id = "host-a"
note.event_id = id.copy()
note.time_unix = 100
note.component = "host"
note.severity = "info"
note.state = "event"
note.source = "operator"
note.code = "note"
note.message = "the fan was replaced"
var written = List[Record]()
written.append(note.copy())
written.append(note.copy())
log.write(written)
var held = log.page(Query.of_limit(10))
assert_equal(len(held), 1)
assert_equal(held[0].place().token(), "100.host-a." + id)
```

A baseline is kept as one document whose keys are sorted, so two coordinators that keep the same baseline write the same bytes, and a
capacity that lost memory is judged against the most the host held:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_alerts.baseline import HostBaseline
from hostkeeper_coordinator_alerts.baseline_store import MemoryBaselines

var store = MemoryBaselines()
var baseline = HostBaseline()
baseline.boot_id = "b1"
store.put("host-a", baseline.copy())
assert_true(store.get("host-a").value() == baseline)
assert_true(not store.get("host-b"))
assert_true(baseline.to_json().startswith('{"boot_first_unix":0,"boot_id":"b1"'))
```

An alert is a message about a subject, and the line the coordinator logs when it first appears carries the alert's token and what it is
about; the token of a kind is the one the Rust logs:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject, alert_line
from hostkeeper_coordinator_alerts.kind import Kind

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

Each example below is built and run with the package (`buck2 build //src/hostkeeper_coordinator_alerts:hostkeeper_coordinator_alerts`). The
parts of a coordinator they need come from the `testing_*` modules and from the test helpers of the packages this one builds on. What
they do not show is what needs a running PostgreSQL server: `PgHardwareLog`, `PgBaselines` and `PgAlerts` are held to the same
contracts as their in-memory counterparts by the package's tests that start a server (`tests/test_hardware_rows.mojo`,
`tests/test_baseline_rows.mojo`, `tests/test_alert_rows.mojo`). `StoredEnrollment` needs the enrollment's CA fixture, which an example is not given, so `tests/test_enrollment_read.mojo` holds it.

### The hardware event log and the records the coordinator writes

The coordinator writes its own records to a host's log stamped with the host, its machine serial and the time now, and with the texts
cut at a character boundary; `host_records` reads them back, newest first, and a record written again is left as it is:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig
from hostkeeper_coordinator_alerts.hardware_log import MemoryLog
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.log_records import cut, host_records, stamp_own, write_own_records
from hostkeeper_coordinator_alerts.testing_hardware import host

assert_equal(cut("abc", 10), "abc")
assert_equal(cut("aéb", 2), "a")
assert_equal(cut("aéb", 3), "aé")

var rig = GroupsRig()
rig.unix.set(1_800_000_007)
var log = MemoryLog()
var first = Record()
first.event_id = "own:1"
first.time_unix = 100
first.component = "host"
first.severity = "info"
first.state = "event"
first.source = "coordinator"
first.code = "alert_raised"
first.message = "first"
first.host_id = "another"
var second = first.copy()
second.event_id = "own:2"
second.time_unix = 200
second.message = "second"
var mine = List[Record]()
mine.append(first.copy())
mine.append(second.copy())

var stamped = stamp_own(mine, host("d1"), "SN-1", 5)
assert_equal(stamped[0].host_id, "d1")
assert_equal(stamped[0].machine_serial, "SN-1")
assert_equal(stamped[0].observed_unix, 5)

write_own_records(rig.c.core, FakeEnrolled(), log, host("d1"), mine)
var held = host_records(log, host("d1"))
assert_equal(len(held), 2)
assert_equal(held[0].event_id, "own:2")
assert_equal(held[1].event_id, "own:1")
assert_equal(held[0].observed_unix, 1_800_000_007)
assert_equal(len(host_records(log, host("d2"))), 0)

rig.unix.set(1_800_000_100)
write_own_records(rig.c.core, FakeEnrolled(), log, host("d1"), mine)
assert_equal(len(host_records(log, host("d1"))), 2)
assert_equal(host_records(log, host("d1"))[1].observed_unix, 1_800_000_007)
```

The tokens of a record's component, severity and state follow the numbers of the generated enums, and what a `Hardware.Log` request
asks for becomes a `Query` (`query_of`) whose severity filter lists every severity at least as bad as the one asked:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_proto.host_health import HardwareComponent, HardwareEventState, HardwareSeverity
from hostkeeper_coordinator_alerts.hardware_log import MAX_LOG_PAGE, query_of
from hostkeeper_coordinator_alerts.hardware_record import (
    Query,
    component_token,
    component_tokens,
    severity_token,
    severity_tokens,
    state_token,
    state_tokens,
)
from hostkeeper_coordinator_alerts.testing_hardware import request

assert_equal(component_token(HardwareComponent.HARDWARE_COMPONENT_MEMORY), "memory")
assert_equal(component_token(9), "unspecified")
assert_equal(len(component_tokens()), HardwareComponent.HARDWARE_COMPONENT_HOST + 1)
assert_equal(severity_token(HardwareSeverity.HARDWARE_SEVERITY_CRITICAL), "critical")
assert_equal(severity_token(4), "unspecified")
assert_equal(len(severity_tokens()), HardwareSeverity.HARDWARE_SEVERITY_CRITICAL + 1)
assert_equal(state_token(HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED), "asserted")
assert_equal(state_token(4), "unspecified")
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
```

A host's health carries hardware events; `write_hardware_events` writes them to its log stamped with the host, the boot, the time now
and the serial of the inventory record the host's enrollment matches (`machine_serial`, over the core's inventory, and
`machine_serial_in`, over an inventory it is given), and `hardware_log` answers an operator's `Hardware.Log` request:

```mojo
from std.testing import assert_equal
from hostkeeper_coordinator_groups.claims import Claims
from hostkeeper_coordinator_groups.seams import EnrolledHost
from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig, caller
from hostkeeper_coordinator_groups.testing_inventory import record as inventory_record
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_proto.host_health import HardwareEvent
from hostkeeper_coordinator_alerts.hardware_calls import (
    hardware_log,
    machine_serial,
    machine_serial_in,
    write_hardware_events,
)
from hostkeeper_coordinator_alerts.hardware_log import MemoryLog
from hostkeeper_coordinator_alerts.testing_hardware import event, health, host, request

var rig = GroupsRig()
rig.unix.set(1_800_000_000)
var open = rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
open.state.inventory.append(inventory_record("host-a", List[String](), String(), "C02XYZ"))
_ = rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))
var enrolled = FakeEnrolled()
var matching = List[EnrolledHost]()
matching.append(EnrolledHost("host-a", "web", String()))
matching[0].claims = Claims(List[String](), String(), "c02xyz")
enrolled.enroll_host(matching[0].copy())
enrolled.enroll("host-b", "web", String())

assert_equal(machine_serial(rig.c.core, enrolled, host("host-a")), "C02XYZ")
assert_equal(machine_serial(rig.c.core, enrolled, host("host-b")), "")
assert_equal(
    machine_serial_in(enrolled, rig.c.core.ops.state().inventory, host("host-a")), "C02XYZ"
)

var log = MemoryLog()
var events = List[HardwareEvent]()
events.append(event("sel:01"))
write_hardware_events(rig.c.core, enrolled, log, host("host-a"), health(events^))
var answered = hardware_log(caller(), log, request())
assert_equal(len(answered.records), 1)
assert_equal(answered.records[0].host_id, "host-a")
assert_equal(answered.records[0].machine_serial, "C02XYZ")
assert_equal(answered.records[0].event.value().event_id, "sel:01")
assert_equal(answered.next_page_token, "")
```

The note of an operator's put back is written to the host's log by `LogNotes` (`log_notes` makes one over a core, the enrolled hosts,
a log and the healths), which reads the boot from the host's last health:

```mojo
from std.testing import assert_equal
from hostkeeper_wire import HostId
from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig
from hostkeeper_coordinator_maintenance.maintenance_operator import PutBackNote
from hostkeeper_coordinator_alerts.hardware_notes import log_notes, record_of
from hostkeeper_coordinator_alerts.host_health import HealthReports
from hostkeeper_coordinator_alerts.log_records import host_records
from hostkeeper_coordinator_alerts.testing_alerts import health_in
from hostkeeper_coordinator_alerts.testing_hardware import Faulty

var rig = GroupsRig()
rig.unix.set(1_800_000_000)
var reports = HealthReports()
reports.note(HostId.parse("h1"), health_in("b9"))
var log = Faulty()
var notes = log_notes(rig.c.core, FakeEnrolled(), log, reports)
assert_equal(notes.boot_id_of(HostId.parse("h1")), "b9")
assert_equal(notes.boot_id_of(HostId.parse("h2")), "")

var note = PutBackNote("h1", "note:1", 1_799_999_990, "b9", "replaced DIMM D1", "put_back run-1", "alice")
var record = record_of(note)
assert_equal(record.event_id, "note:1")
assert_equal(record.message, "replaced DIMM D1")
assert_equal(record.machine_serial, "")

notes.write_note(HostId.parse("h1"), note.copy())
var held = host_records(log, HostId.parse("h1"))
assert_equal(len(held), 1)
assert_equal(held[0].by, "alice")
assert_equal(held[0].boot_id, "b9")
assert_equal(held[0].observed_unix, 1_800_000_000)
```

The reports a host sends, kept beside its health, are forgotten when the host is retired and are shown with the host when an operator
lists it:

```mojo
from std.testing import assert_equal, assert_true
from proto_codec import encode_proto
from hostkeeper_proto.agent import FullDiskAccess, ProbeStep, RemoteLoginProbe, SerialConsoleReport
from hostkeeper_proto.host_health import HardwareEvent
from hostkeeper_coordinator_groups.testing_inventory import blank_host
from hostkeeper_coordinator_alerts.host_reports import HostReports, forget_host, show_reports
from hostkeeper_coordinator_alerts.host_show import empty_heartbeat, ensure_heartbeat
from hostkeeper_coordinator_alerts.testing_hardware import health, host

var reports = HostReports()
reports.health.note(host("s1"), health(List[HardwareEvent]()))
reports.serial_console.note(host("s1"), SerialConsoleReport("ttyS0", "applied", String()))
reports.full_disk_access.note(host("s1"), FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_GRANTED))
reports.remote_login_probes.note(host("s1"), RemoteLoginProbe(1, List[ProbeStep]()))

var shown = blank_host("s1")
show_reports(reports, host("s1"), shown)
assert_true(Bool(shown.heartbeat.value().serial_console))
assert_true(Bool(shown.heartbeat.value().remote_login_probe))
assert_equal(Int(shown.full_disk_access.value), FullDiskAccess.FULL_DISK_ACCESS_GRANTED)

forget_host(reports, host("s1"))
var gone = blank_host("s1")
show_reports(reports, host("s1"), gone)
assert_equal(encode_proto(gone), encode_proto(blank_host("s1")))

var bare = blank_host("s2")
ensure_heartbeat(bare)
assert_equal(encode_proto(bare.heartbeat.value()), encode_proto(empty_heartbeat()))
```

### The bounds of a host's health

A health a host reports is refused when it breaks a bound, and the error names the first one broken in the words the Rust uses; the
health facts of a service are bounded too, and the sources a Linux host and a Mac are expected to have are listed:

```mojo
from std.testing import assert_equal
from hostkeeper_proto.host_health import HardwareEvent, HostHealth
from hostkeeper_coordinator_fleet.testing import service_beat
from hostkeeper_coordinator_alerts.health_bounds import (
    HealthError,
    MAX_BOOT_ID,
    MAX_HEALTH_REASON,
    check_health,
    check_service,
    expected_linux_sources,
    expected_mac_sources,
)
from hostkeeper_coordinator_alerts.testing_hardware import event, health
from hostkeeper_coordinator_alerts.testing_health import incident, repeat

check_health(incident())

var over = List[HostHealth]()
over.append(incident())
over[0].boot_id = repeat("0", MAX_BOOT_ID + 1)
var refused = String()
try:
    check_health(over[0])
except why:
    assert_equal(why, HealthError.too_long("boot_id", MAX_BOOT_ID + 1, MAX_BOOT_ID))
    refused = String(why)
assert_equal(refused, "boot_id is " + String(MAX_BOOT_ID + 1) + " bytes, more than " + String(MAX_BOOT_ID))

var nameless = List[HardwareEvent]()
nameless.append(event(""))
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

assert_equal(expected_linux_sources(), ["sel", "rasdaemon", "smart", "journal"])
assert_equal(expected_mac_sources(), ["panic", "diskutil", "thermal", "system_profiler"])
```

### Capacity baselines

The judge compares what a host reports with the marks it held and answers the records it owes the host's log and the baseline that
follows; its arithmetic saturates at the ends of 64 bits instead of wrapping, and a shortage is told in GiB to a tenth:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_coordinator_alerts.baseline import Open
from hostkeeper_coordinator_alerts.baseline_judge import (
    count_differs,
    ended_record,
    gib,
    judge,
    saturating_add,
    saturating_mul,
    saturating_sub,
    under_installed,
)
from hostkeeper_coordinator_alerts.testing_baseline import NOW, capacity
from hostkeeper_coordinator_alerts.testing_judge import HOST_KIB, confirmed, report

var prev = confirmed(capacity(HOST_KIB))
var fewer = capacity(HOST_KIB)
fewer.cpus_present = 63
var judged = judge(prev, report(fewer), NOW)
assert_equal(len(judged.records), 1)
assert_equal(judged.records[0].code, "capacity_short")
assert_equal(judged.records[0].state, "asserted")
assert_equal(judged.records[0].message, "CPUs: 63 present, was 64")
assert_equal(judged.next.boot_id, "b1")
assert_equal(len(judge(prev, report(capacity(HOST_KIB)), NOW).records), 0)

var ended = ended_record(Open("memory", "memory", "baseline:x"), "b1", NOW)
assert_equal(ended.state, "deasserted")
assert_equal(ended.about, "baseline:x")
assert_equal(ended.message, "Capacity restored: memory")

var most: UInt64 = 18446744073709551615
assert_equal(saturating_add(most, 1), most)
assert_equal(saturating_sub(3, 5), 0)
assert_equal(saturating_mul(most, 2), most)
assert_true(under_installed(19_922_943, UInt64(20) << 30))
assert_true(not under_installed(19_922_944, UInt64(20) << 30))
assert_true(count_differs(15, 16))
assert_true(not count_differs(16, 16))
assert_equal(gib(1_048_576 + 524_288), "1.5")
```

A baseline is judged and kept by the coordinator over a store of baselines: the installed memory the inventory names is set first
(`set_installed_memory`), a health that reports less than 95% of it is a short boot once it lasts, and a host heard as a Mac or in a
turn of a maintenance run is known to the judge through `is_mac` and `in_maintenance_turn`. `rebaseline_capacity` makes the last report
the baseline and ends the assertions open, and `BaselinesOver` is the seam the groups package reads the installed memory through:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_wire import Platform
from hostkeeper_coordinator_store.maintenance_runs import Step
from hostkeeper_coordinator_groups.testing import FakeEnrolled
from hostkeeper_coordinator_alerts.baseline_store import (
    BaselinesOver,
    MemoryBaselines,
    in_maintenance_turn,
    is_mac,
    judge_health,
    rebaseline_capacity,
    set_installed_memory,
)
from hostkeeper_coordinator_alerts.hardware_log import MemoryLog
from hostkeeper_coordinator_alerts.log_records import host_records
from hostkeeper_coordinator_alerts.testing_baseline import (
    AFTER,
    BEFORE,
    INSTALLED,
    NOW,
    Turn,
    hear_as,
    health,
    rig_at_now,
    seed_run,
    two_open,
)
from hostkeeper_coordinator_alerts.testing_hardware import host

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
assert_equal(len(written), 1)
assert_equal(written[0].code, "capacity_short")
assert_equal(len(store.get("s1").value().open), 1)

var over = BaselinesOver(store.copy())
var memories = over.installed_memories()
assert_equal(len(memories), 1)
assert_equal(memories[0].bytes, INSTALLED)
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
var turns = List[Turn]()
turns.append(Turn("m1", Step.REBOOTING))
turns.append(Turn("l1", Step.DONE))
seed_run(rig, turns)
assert_true(in_maintenance_turn(rig.c.core, host("m1")))
assert_true(not in_maintenance_turn(rig.c.core, host("l1")))
```

### The health of a heartbeat and the reports a host keeps

`hear_health` writes the records of a heartbeat's health to the host's log and names them, keeps the health as the host's last and
judges its capacity; a daemon that did not announce `host-health-v1` has nothing written:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_proto.host_health import HardwareEvent, HostHealth
from hostkeeper_coordinator_fleet.testing import who
from hostkeeper_coordinator_groups.testing import FakeEnrolled
from hostkeeper_coordinator_alerts.baseline_store import MemoryBaselines
from hostkeeper_coordinator_alerts.hardware_log import MemoryLog
from hostkeeper_coordinator_alerts.host_health import HealthReports, hear_health
from hostkeeper_coordinator_alerts.log_records import host_records
from hostkeeper_coordinator_alerts.testing_baseline import rig_at_now
from hostkeeper_coordinator_alerts.testing_hardware import event, health, host

var rig = rig_at_now()
var store = MemoryBaselines()
var log = MemoryLog()
var reports = HealthReports()
var events = List[HardwareEvent]()
events.append(event("sel:01"))
events.append(event("sel:02"))
var sent = health(events^)

var heard = hear_health(
    rig.c.core, FakeEnrolled(), log, store, reports, who("s1", "storage"), True, Optional[HostHealth](sent.copy())
)
assert_equal(heard, ["sel:01", "sel:02"])
assert_equal(len(host_records(log, host("s1"))), 2)
assert_equal(reports.hosts(), ["s1"])
assert_equal(reports.last(host("s1")).value().boot_id, "b7c1")
assert_equal(store.get("s1").value().boot_id, "b7c1")

var unannounced = hear_health(
    rig.c.core, FakeEnrolled(), log, store, reports, who("s2", "storage"), False, Optional[HostHealth](sent.copy())
)
assert_equal(len(unannounced), 0)
assert_equal(len(host_records(log, host("s2"))), 0)
assert_true(not reports.last(host("s2")))
```

A BMC report is read only with a usable IPv4 address and a MAC (`ipv4`, `read`), and `hear_bmc` keeps it with the enrollment
(`BmcNotes`; `NoBmcNotes` is no enrollment), counting a report that breaks a rule as a dropped fact:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_proto.agent import BmcReport
from hostkeeper_wire import HostId
from hostkeeper_coordinator_fleet.testing import who
from hostkeeper_coordinator_groups.testing import GroupsRig
from hostkeeper_coordinator_alerts.bmc_report import BmcNotes, FACT, HostBmc, NoBmcNotes, hear_bmc, ipv4, read
from hostkeeper_coordinator_alerts.host_show import empty_heartbeat

assert_equal(ipv4("192.0.2.12").value()[3], 12)
assert_true(not ipv4("192.0.2"))
assert_true(not ipv4("192.0.2.256"))
assert_equal(read(BmcReport("192.0.2.12", "0C-C4-7A-00-00-01")).value(), HostBmc("192.0.2.12", "0c:c4:7a:00:00:01"))
assert_true(not read(BmcReport("0.0.0.0", "0c:c4:7a:00:00:01")))
assert_true(not read(BmcReport("192.0.2.12", "00:00:00:00:00:00")))

var rig = GroupsRig()
var notes = NoBmcNotes()
var beat = empty_heartbeat()
beat.bmc = Optional[BmcReport](BmcReport("192.0.2.12", "0c:c4:7a:00:00:01"))
hear_bmc(rig.c.core, notes, who("s1", "storage"), beat)
assert_equal(rig.c.core.extras_dropped(String(FACT)), 0)
beat.bmc = Optional[BmcReport](BmcReport("0.0.0.0", "0c:c4:7a:00:00:01"))
hear_bmc(rig.c.core, notes, who("s1", "storage"), beat)
assert_equal(rig.c.core.extras_dropped(String(FACT)), 1)
```

The serial console report of a host is kept as it was said when it keeps the rules (an unknown state is kept as `other`, a long detail
is cut), a Full Disk Access state replaces the one before and an unspecified one forgets it, and the Remote Login probe is kept when
it keeps the rules of its steps; each is shown with the host, and each reports a bad one as a dropped fact:

```mojo
from std.testing import assert_equal, assert_true
from proto_codec import encode_proto
from hostkeeper_proto.agent import FullDiskAccess, ProbeStep, RemoteLoginProbe, SerialConsoleReport
from hostkeeper_coordinator_fleet.testing import who
from hostkeeper_coordinator_groups.testing import GroupsRig
from hostkeeper_coordinator_groups.testing_inventory import blank_host
from hostkeeper_coordinator_alerts.full_disk_access import (
    Reported,
    hear_full_disk_access,
    known_state,
    show_full_disk_access,
)
from hostkeeper_coordinator_alerts.host_show import empty_heartbeat
from hostkeeper_coordinator_alerts.remote_login_probe import (
    Probes,
    hear_remote_login_probe,
    keeps_rules,
    show_remote_login_probe,
)
from hostkeeper_coordinator_alerts.serial_console_report import (
    FACT,
    STATES,
    SerialConsoleReports,
    hear_serial_console_report,
    kept,
    show_serial_console_report,
)
from hostkeeper_coordinator_alerts.testing_hardware import host

var rig = GroupsRig()
var node = who("node-07", "daemon")
var id = host("node-07")

assert_true("applied" in STATES())
assert_equal(kept(SerialConsoleReport("ttyS1", "rebooting", String())).value().state, "other")
assert_true(not kept(SerialConsoleReport("ttyUSB0", "applied", String())))
var consoles = SerialConsoleReports()
var beat = empty_heartbeat()
beat.serial_console = Optional[SerialConsoleReport](SerialConsoleReport("ttyS1", "reboot_pending", String()))
hear_serial_console_report(rig.c.core, consoles, node, beat)
assert_equal(consoles.report_of(id).value().state, "reboot_pending")
var shown = blank_host("node-07")
show_serial_console_report(consoles, id, shown)
assert_equal(shown.heartbeat.value().serial_console.value().port, "ttyS1")
beat.serial_console = Optional[SerialConsoleReport](SerialConsoleReport("ttyUSB0", "applied", String()))
hear_serial_console_report(rig.c.core, consoles, node, beat)
assert_equal(rig.c.core.extras_dropped(String(FACT)), 1)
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

var steps = List[ProbeStep]()
steps.append(ProbeStep("remote_login_set_on", List[String](), Optional[Int32](), String(), String(), String(), False))
var probe = RemoteLoginProbe(1_700_000_000, steps^)
assert_true(keeps_rules(probe))
var bad_steps = List[ProbeStep]()
bad_steps.append(ProbeStep("Bad Name", List[String](), Optional[Int32](), String(), String(), String(), False))
assert_true(not keeps_rules(RemoteLoginProbe(0, bad_steps^)))
var probes = Probes()
var probe_beat = empty_heartbeat()
probe_beat.remote_login_probe = Optional[RemoteLoginProbe](probe.copy())
hear_remote_login_probe(rig.c.core, probes, who("m1", "daemon"), probe_beat)
assert_equal(encode_proto(probes.of(host("m1")).value()), encode_proto(probe))
var probed = blank_host("m1")
show_remote_login_probe(probes, host("m1"), probed)
assert_equal(len(probed.heartbeat.value().remote_login_probe.value().steps), 1)
```

### The alerts of host health

The alerts of a fleet are sorted by subject with the first alert of a subject kept (`sorted_alerts`); `alert_proto` is what
`Alerts.List` answers of one and takes the severity of its own, else its kind's; `log_alert` writes the error line the coordinator logs
when an alert first appears; and a halt is worded by `halted_by` (an operator's, or the host and the check that reported it, with what
the host said quoted) and `halt_holds` (what it holds):

```mojo
from std.testing import assert_equal
from hostkeeper_decide.testing import version
from hostkeeper_proto.operator import AlertKind, AlertSeverity
from hostkeeper_wire import Outcome, UpdateResult
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_alerts.alerts import Alert, Observed, Said, Subject, alert_proto, halt_holds, halted_by, log_alert, sorted_alerts
from hostkeeper_coordinator_alerts.kind import Kind

var alerts = List[Alert]()
alerts.append(Alert(Subject.of(Kind.SILENT_HOST, host="d2"), "first d2", Said()))
alerts.append(Alert(Subject.of(Kind.HALT, host="d9"), "halt", Said()))
alerts.append(Alert(Subject.of(Kind.SILENT_HOST, host="d1"), "d1", Said()))
alerts.append(Alert(Subject.of(Kind.SILENT_HOST, host="d2"), "second d2", Said()))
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
```

A filesystem nearly full (`storage_failing`: a warning from 90% used, a critical alert from 97%, `used_percent` cut down) and a source
the host is expected to have and reports unsupported or unreadable (`host_not_monitored`) are alerts a health says by itself; a
health that lists no filesystem or no source says nothing of them:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_proto.host_health import Baseline, FilesystemUse, HardwareEvent, HostHealth, SourceState, SourceStatus
from hostkeeper_proto.operator import AlertKind, AlertSeverity
from hostkeeper_coordinator_alerts.health import host_not_monitored, storage_failing, used_percent

var size: UInt64 = 100_000_000_000
var filesystems = List[FilesystemUse]()
filesystems.append(FilesystemUse("/", size, size - size // 10_000 * 9_700))
filesystems.append(FilesystemUse("/boot", size, size - size // 10_000 * 9_100))
filesystems.append(FilesystemUse("/data", size, size - size // 10_000 * 5_000))
var sources = List[SourceState]()
sources.append(SourceState("smart", SourceStatus(SourceStatus.SOURCE_STATUS_OK), String()))
sources.append(SourceState("rasdaemon", SourceStatus(SourceStatus.SOURCE_STATUS_UNSUPPORTED), "no database"))
var health = HostHealth(List[HardwareEvent](), Optional[Baseline](), "b1", 0, False, sources^, filesystems^)

var found_full = storage_failing(health)
var full = found_full.take()
assert_equal(len(full), 2)
assert_equal(full[0].kind.number(), AlertKind.ALERT_KIND_STORAGE_FAILING)
assert_equal(full[0].severity.number(), AlertSeverity.ALERT_SEVERITY_CRITICAL)
assert_equal(full[0].message, "filesystem / is 97% full: 3000000000 of 100000000000 bytes available")
assert_equal(full[1].severity.number(), AlertSeverity.ALERT_SEVERITY_WARNING)
assert_equal(used_percent(FilesystemUse("/", 3, 1)).value(), 66)
assert_true(not used_percent(FilesystemUse("/", 0, 0)))

var found_lacking = host_not_monitored(health)
var lacking = found_lacking.take()
assert_equal(len(lacking), 1)
assert_equal(lacking[0].finding, "not_monitored/rasdaemon")
assert_equal(lacking[0].message, "rasdaemon is not monitored, unsupported: no database")
assert_true(not host_not_monitored(HostHealth(List[HardwareEvent](), Optional[Baseline](), "b1", 0, False, List[SourceState](), List[FilesystemUse]())))
```

The alerts of a host's log and of its services are derived from the facts the coordinator reads (`health_facts`: the last health, the
services and the log of each host heard); `derive` of `log_alerts` makes the hardware ones, `derive` of `service_alerts` the unhealthy
and crash-looping services, `link` names the hardware alert that is a service's likely cause, and `stamp_last_seen` tells when each
host was last heard:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_wire import HostId
from hostkeeper_proto.operator import AlertSeverity
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_groups.service_health import MemoryUnhealthy, ServiceReports
from hostkeeper_coordinator_groups.testing import FakeEnrolled
from hostkeeper_coordinator_alerts.alerts import At, sorted_alerts
from hostkeeper_coordinator_alerts.cause import link
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_alerts import derive as derive_log, health_facts, severity_token, stamp_last_seen
from hostkeeper_coordinator_alerts.service_alerts import derive as derive_services
from hostkeeper_coordinator_alerts.testing_world import NOW, World
from hostkeeper_coordinator_alerts.thresholds import Thresholds

var world = World()
world.hear("d1", 990)
var fault = Record()
fault.event_id = "sel:1"
fault.host_id = "d1"
fault.time_unix = NOW - 100
fault.boot_id = "b1"
fault.component = "memory"
fault.subject = "DIMM D1"
fault.severity = "critical"
fault.state = "event"
fault.source = "sel"
fault.code = "memory_uncorrectable"
fault.message = "Uncorrectable ECC error on DIMM D1"
var records = List[Record]()
records.append(fault^)
world.write("d1", records^)

var at = At(1_000, NOW)
var ids = List[HostId]()
ids.append(HostId.parse("d1"))
var facts = health_facts(world.reports, ServiceReports(), MemoryUnhealthy(), FakeEnrolled(), world.log, False, ids)
var ops = OpsState()
var found = derive_log(ops, facts, at)
found.extend(derive_services(ops, facts, at, Thresholds()))
var sorted = sorted_alerts(found^)
link(sorted, facts, Thresholds().cause_window_secs)
stamp_last_seen(sorted, world.fleet, at)

assert_true(len(sorted) >= 1)
var faults = 0
for i in range(len(sorted)):
    if sorted[i].subject.kind == Kind.HARDWARE_FAULT:
        faults += 1
        assert_equal(sorted[i].message, "d1: Uncorrectable ECC error on DIMM D1")
        assert_equal(sorted[i].said.events, ["sel:1"])
assert_equal(faults, 1)
assert_equal(severity_token(AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL)), "critical")
```

### The alerts of the fleet, its groups, its prerequisites, the Xcode store and the enrollment

The halts of the packages of host groups are alerts of their own, worded with the group (`halts_in`); a host of the fleet whose last
prerequisites report holds a failed state is one `prerequisite_failed` alert (`prerequisite_failures`); the alerts of the Xcode store
and of the fleet's silent and job-refusing hosts are worded from the facts those packages answer:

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
from hostkeeper_decide.testing import LEGACY, beat, id, version
from hostkeeper_proto.agent import PrerequisiteState, PrerequisiteStatus, PrerequisitesRefusal, PrerequisitesReport
from hostkeeper_wire import Health, Platform, UpdateResult
from hostkeeper_coordinator_alerts.alerts import Subject
from hostkeeper_coordinator_alerts.fleet_alerts import host_refuses_jobs, silent_while_updating
from hostkeeper_coordinator_alerts.group_alerts import halts_in
from hostkeeper_coordinator_alerts.host_map import HostMap
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.prerequisite_alerts import prerequisite_failures
from hostkeeper_coordinator_alerts.xcode_alerts import version_taken, xcode_release_waiting

var packages = List[String]()
packages.append("web")
var table = OrderedMap[HostGroup]()
_ = table.insert("alpha", HostGroup(packages.copy(), Policy(), 1, "test", 0, OrderedMap[GroupDesired]()))
var groups = HostGroups(table^)
var ops = OpsState()
var marks = ServiceOps()
marks.halt = Optional[Halt](Halt("", "check", version("1.0"), Optional[UpdateResult](), HaltOrigin.OPERATOR))
ops.put_marks_in(Optional[GroupName](GroupName.parse("alpha")), "web", marks^)
var halts = halts_in(ops, groups)
assert_equal(len(halts), 1)
assert_equal(
    halts[0].message,
    "web is halted at 1.0 by an operator in host group alpha: nothing is ordered for it there until an operator clears the halt",
)

var fleet = Fleet(0, QUIET_START)
var node = Node("daemon", Platform.LINUX_X86_64, 990)
node.announced.put(String(LEGACY), Health.HEALTHY)
node.features.append(String(FEATURE))
fleet.note_node(id("d1"), node^)
fleet.record_named_in(String(LEGACY), id("d1"), "daemon", beat("1.0"), 990)
var broken = PrerequisiteState(
    "xcode-command-line-tools", PrerequisiteStatus(PrerequisiteStatus.PREREQUISITE_STATUS_FAILED), String(), "pkgutil exited 2", 0, 1, 1_800_000_060
)
var states = List[PrerequisiteState]()
states.append(broken^)
var reports = HostMap[PrerequisitesReport]()
reports.put("d1", PrerequisitesReport(String(), Optional[PrerequisitesRefusal](), states^))
var failed = prerequisite_failures(fleet, reports)
assert_equal(len(failed), 1)
assert_true(failed[0].subject == Subject.of(Kind.PREREQUISITE_FAILED, host="d1"))

var taken = List[Taken]()
taken.append(Taken("27.2", "27B52", "27B53"))
assert_equal(version_taken(taken)[0].subject.version, "27.2")
assert_equal(len(version_taken(List[Taken]())), 0)
var waiting = xcode_release_waiting(Optional[XcodeRelease](release("27.2", "27B52", Channel.RELEASE)))
assert_equal(len(waiting), 1)
assert_equal(waiting[0].subject.kind, Kind.XCODE_RELEASE_WAITING)
assert_equal(len(xcode_release_waiting(Optional[XcodeRelease]())), 0)

var silent = List[SilentUpdate]()
silent.append(SilentUpdate("store", "d1", "2.0", 3600, SilentUpdate.REPORTED))
var silence = silent_while_updating(silent)
assert_equal(len(silence), 1)
assert_equal(silence[0].subject.kind, Kind.SILENT_WHILE_UPDATING)
assert_true("for 3600 s and its last word was an update of store to 2.0" in silence[0].message)

var refusing = List[RefusingHost]()
refusing.append(RefusingHost("mac-1", "provider-down", 840, List[String](), 1_800_000_060, 16))
var refused = host_refuses_jobs(refusing)
assert_equal(len(refused), 1)
assert_equal(refused[0].subject.kind, Kind.HOST_REFUSES_JOBS)
assert_equal(refused[0].subject.host, "mac-1")
assert_equal(refused[0].said.reason, "provider-down")
```

### The alerts of the maintenance runs and of the updates due

A host rebooting in its turn of a maintenance run is not silent while the turn lasts (`silent_hosts`); once it has been silent for its
group's `return_secs`, an observation stores the turn as not back (`rebooting_turns` lists the turns stored rebooting,
`not_back_gone` those whose silence has lasted, `mark_not_back` stores them audited, `note_not_back` does both) and `not_back` is the
alert of each turn so stored:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_proto.agent_maintenance import MaintenanceStep
from hostkeeper_wire import HostId
from hostkeeper_coordinator_store.maintenance_runs import Step
from hostkeeper_coordinator_maintenance.testing_calls import GROUP, batch_policy, ids
from hostkeeper_coordinator_maintenance.testing_engine import at_step, scheduled, starts, tell, turn_of
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.turns import in_turn
from hostkeeper_coordinator_alerts.maintenance_alerts import (
    mark_not_back,
    not_back,
    not_back_gone,
    note_not_back,
    rebooting_turns,
    silent_hosts,
)

var rig = scheduled(batch_policy(1, 0), ids("h1", "h2"))
assert_true(starts(rig, "h1"))
_ = tell(rig, "h1", at_step(MaintenanceStep.MAINTENANCE_STEP_REBOOTING))
assert_true(turn_of(rig, "h1").step == Step.REBOOTING)
ref core = rig.farm.world.rig.c.core

var rebooting = rebooting_turns(core.ops.state())
assert_true(in_turn(core.ops.state(), "h1"))
assert_true(not in_turn(core.ops.state(), "h2"))
assert_equal(len(rebooting), 1)
var heard = core.fleet_state().fleet.node(HostId.parse("h1")).value().seen
var silent_for = heard + 1_300
var silent = silent_hosts(core.fleet_state().fleet, core.ops.state(), silent_for, 300)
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
assert_equal(len(alerts), 1)
assert_equal(alerts[0].subject.kind, Kind.MAINTENANCE_NOT_BACK)
assert_equal(alerts[0].subject.host, "h1")
assert_equal(alerts[0].subject.group, String(GROUP))
note_not_back(core)
assert_equal(len(not_back(core.ops.state())), 1)
```

Hosts with updates due are counted in one `updates_due` alert for each host group, over the facts `due_facts` reads from the
coordinator (the groups that allow a major upgrade of macOS, the hosts Xcode is due on and the reports kept) and the groups
`groups_of_reports` reads the enrollment for, none when the coordinator holds no host group:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_wire import HostId
from hostkeeper_coordinator_maintenance.testing_calls import GROUP, MaintRig, batch_policy, linux, linux_reboot, macos
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.updates import due_facts, groups_of_reports, updates_due

var empty = MaintRig()
empty.hear("n1", True, linux())
assert_true(not groups_of_reports(empty.farm.world.rig.c.core, empty.farm.world.enrolled, empty.kept))

var rig = MaintRig()
rig.put_group("major", batch_policy(1, 0, macos_major=True))
rig.member("major", "m1")
rig.hear("m1", True, macos())
rig.put_group("plain", batch_policy(1, 0))
rig.member("plain", "p1")
rig.hear("p1", True, linux_reboot())
var held = groups_of_reports(rig.farm.world.rig.c.core, rig.farm.world.enrolled, rig.kept)
assert_equal(held.value().get("m1").value(), "major")

var facts = due_facts(rig.farm.world.rig.c.core, rig.farm.world.enrolled, rig.farm.xcode, rig.kept)
assert_true(facts.macos_major.contains("major"))
assert_true(not facts.macos_major.contains("plain"))
assert_true(Bool(facts.kept.get(HostId.parse("m1"))))

var due = updates_due(rig.farm.world.rig.c.core.fleet_state().fleet, facts)
for i in range(len(due)):
    assert_equal(due[i].subject.kind, Kind.UPDATES_DUE)
assert_true(len(due) >= 1)
```

### The facts of the enrollment and every alert at a time

The four things the alerts ask of the enrollment are read once per observation into `EnrollmentFacts` (`enrollment_facts` over an
`EnrollmentRead`: `NoEnrollment` for a coordinator without one, `FakeEnrollment` for a test); a duplicate claim names the enrolled host
it collides with (`collides_with`: the host it renews, else the host of a recorded approval that shares its machine id or a universally
administered MAC):

```mojo
from std.testing import assert_equal, assert_false, assert_true
from hostkeeper_enrollment.rows import RecordedApproval, RequestView, STATE_DUPLICATE_CLAIM, STATE_PENDING
from hostkeeper_enrollment.names import HostId as EnrolledId
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.testing import claims as claims_of
from hostkeeper_wire import HostId
from hostkeeper_coordinator_alerts.collides import collides_with
from hostkeeper_coordinator_alerts.enrollment_read import NoEnrollment, enrollment_facts
from hostkeeper_coordinator_alerts.testing_observe import FakeEnrollment

var unix: UInt64 = 1_800_000_000
var none = NoEnrollment()
var heard = List[HostId]()
heard.append(HostId.parse("s1"))
assert_equal(len(enrollment_facts(none, heard).waiting), 0)

var store = FakeEnrollment()
store.present = True
for byte in ["0a", "0b"]:
    var key = KeyHash.from_hex(String(byte) * 32)
    store.views.append(
        RequestView(key.take(), STATE_DUPLICATE_CLAIM, claims_of("machine-1"), String(), unix, Optional[EnrolledId](), 0, Optional[EnrolledId](), False, 0, 0)
    )
var pending = KeyHash.from_hex("0c" * 32)
store.views.append(
    RequestView(pending.take(), STATE_PENDING, claims_of("machine-2"), String(), unix, Optional[EnrolledId](), 0, Optional[EnrolledId](), False, 0, 0)
)
var approved = KeyHash.from_hex("01" * 32)
store.approvals.append(
    RecordedApproval(approved.take(), "s1", "storage", String(), List[String](), False, "operator", unix, "racked", claims_of("machine-1"), False)
)
store.not_after = unix + 99
store.duplicates.append("s1")

var facts = enrollment_facts(store, heard)
assert_equal(len(facts.waiting), 3)
assert_true(facts.waiting[0].duplicate_claim)
assert_equal(facts.waiting[0].other_host.value(), "s1")
assert_false(facts.waiting[2].duplicate_claim)
assert_true(facts.duplicates.contains("s1"))
assert_equal(facts.server_not_after.value(), unix + 99)
assert_equal(store.approvals_read, 1)

assert_equal(collides_with(store.views[0], store.approvals).value(), "s1")
assert_true(not collides_with(store.views[2], store.approvals))
```

`derive` makes every alert of the fleet state, the ops state, the services and the enrollment facts at a time, one derivation for each
kind in the Rust's order, sorted by subject; `derive_in` does it over host groups too. The small derivations it is made of can be
asked one by one:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_decide.testing import LEGACY, beat, id, kbf_services, version
from hostkeeper_proto.agent import TrustedRootReason
from hostkeeper_wire import UpdateResult
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_alerts.derivations import (
    abandoned,
    cert_near_expiry,
    duplicate_claims,
    duplicates,
    failed_canaries,
    halts,
    held_on_bad_versions,
    managed,
    store_unreachable,
    trusted_roots,
    waiting_for_operator,
)
from hostkeeper_coordinator_alerts.derive import derive, derive_in
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.testing_derive import UNIX, at, fleet_of, marked, names, quiet_store, shown, waiting
from hostkeeper_coordinator_alerts.thresholds import Thresholds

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
assert_equal(len(near), 1)
assert_equal(near[0].subject.kind, Kind.CERT_NEAR_EXPIRY)
```

### The failures of the hosts of a service

`of_hosts` reads the fleet for the alerts of the hosts of every service: a host whose last report of a service is a failure of the
version wanted of it is a `failed_update` alert that says what the host said, and a halt a host holds of its own is a `host_halt`
that says how long ago it was written (`ago` tells an age in its two largest units):

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.testing import LEGACY, beat, id, kbf_services, version
from hostkeeper_wire import Class, Health, LocalHalt, Outcome, Phase, Platform, Token, UpdateResult, Version
from hostkeeper_coordinator_alerts.alerts import At
from hostkeeper_coordinator_alerts.failures import ago, of_hosts
from hostkeeper_coordinator_alerts.kind import Kind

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
var failed = List[String]()
var stopped = List[String]()
for i in range(len(found)):
    if found[i].subject.kind == Kind.FAILED_UPDATE:
        failed.append(found[i].message.copy())
    if found[i].subject.kind == Kind.HOST_HALT:
        stopped.append(found[i].message.copy())
assert_equal(len(failed), 1)
assert_true(failed[0].startswith('d1 failed kbf 2.0: config_missing ("there is no tierstore.toml")'))
assert_equal(len(stopped), 1)
assert_true("written 9 h 2 min ago" in stopped[0])

assert_equal(ago(59), "59 s")
assert_equal(ago(3_600), "1 h 0 min")
assert_equal(ago(3 * 86_400 + 5 * 3_600 + 7), "3 d 5 h")
```

### The book of the alerts, the journal and the observation

Each coordinator notes the alerts it finds in a `Book`: the alerts are logged once when they first appear, and of many coordinators
over the rows of `alerts` the one whose insert made a row logs the alert. `rowed_keys` are the keys of the alerts that reach the rows,
`observed` notes them and answers each with the second it was first observed, `logged_alert` logs one and keeps the text of its line in
`logged`:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_coordinator_alerts.alert_rows import MemoryAlertRows, NoRows, key, logged_alert, observed, rowed_keys
from hostkeeper_coordinator_alerts.alerts import Alert, alert_line
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.testing_book import UNIX, service_halt
from hostkeeper_coordinator_alerts.thresholds import Thresholds

var halts = List[Alert]()
halts.append(service_halt("db"))
halts.append(service_halt("web"))
var keys = rowed_keys(halts)
assert_equal(len(keys), 2)
assert_equal(keys[0], key(halts[0]))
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
assert_equal(len(logged), 2)
assert_true(not observed(Optional[MemoryAlertRows](), halts, 300, logged))
logged_alert(halts[0], logged)
assert_equal(len(logged), 3)
assert_equal(logged[2], alert_line(halts[0]))

var over_rows = Book[MemoryAlertRows].over(Thresholds(), rows.copy())
assert_equal(over_rows.observe(halts, UNIX)[0].first_unix, 100)
var alone = Book[NoRows](Thresholds())
assert_equal(alone.observe(halts, UNIX)[0].first_unix, UNIX)
assert_equal(len(alone.logged), 2)
assert_equal(alone.observe(halts, UNIX + 15)[0].first_unix, UNIX)
assert_equal(len(alone.logged), 2)
```

The alerts of a host are written to its log as a raising and, once they end, a clearing (`journal_alerts`), keyed by what makes an alert
the same alert (`key_of`); `token_of` reads the kind token back from the message of a raising:

```mojo
from std.testing import assert_equal
from hostkeeper_wire import HostId
from hostkeeper_coordinator_groups.testing import FakeEnrolled
from hostkeeper_coordinator_alerts.alerts import Alert, Observed, Said, Subject
from hostkeeper_coordinator_alerts.journal import journal_alerts, key_of, token_of
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_records import host_records
from hostkeeper_coordinator_alerts.testing_world import NOW, World

var world = World()
var halt = Alert(Subject.of(Kind.HALT, service="kbf", host="d1", version="2.0"), "kbf is halted", Said())
var standing = List[Observed]()
standing.append(Observed(halt.copy(), NOW - 50))
journal_alerts(world.rig.c.core, FakeEnrolled(), world.log, standing, world.facts(["d1"]))
var raised = host_records(world.log, HostId.parse("d1"))
assert_equal(len(raised), 1)
assert_equal(raised[0].code, "alert_raised")
assert_equal(raised[0].raw, "alert " + key_of(halt))
assert_equal(token_of(raised[0]), "halt")

world.unix(NOW + 30)
journal_alerts(world.rig.c.core, FakeEnrolled(), world.log, standing, world.facts(["d1"]))
assert_equal(len(host_records(world.log, HostId.parse("d1"))), 1)
journal_alerts(world.rig.c.core, FakeEnrolled(), world.log, List[Observed](), world.facts(["d1"]))
var ended = host_records(world.log, HostId.parse("d1"))
assert_equal(len(ended), 2)
assert_equal(ended[0].code, "alert_cleared")
```

An observation of a coordinator's alerts notes the turns not back, finds every alert (`find_alerts_with_facts` with the facts of host
health it read, `find_alerts` without them, neither notes anything), notes them in the book, writes the journal and cordons for
repair (`observe_alerts`); `list_alerts` is the operator's `Alerts.List`, which raises `AlertsRefused` over the generated
`AlertsRefusal` for a caller that is not an operator:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_proto.operator import AlertKind, AlertsRefusal, ListAlertsRequest
from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_farm import halt_web, two_hosts
from hostkeeper_coordinator_alerts.alert_rows import NoRows
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.observe import AlertsRefused, find_alerts, find_alerts_with_facts, list_alerts, observe_alerts
from hostkeeper_coordinator_alerts.testing_observe import Station, of_kind
from hostkeeper_coordinator_alerts.thresholds import Thresholds

var world = two_hosts()
halt_web(world, "a bad disk")
var station = Station()
var book = Book[NoRows](Thresholds())
var seams = world.group_seams()

var found = find_alerts_with_facts(
    world.rig.c.core, world.enrolled, station.enrollment, station.log, station.unhealthy, station.xcode, seams, station.reads, Thresholds()
)
assert_equal(found.unix, world.rig.c.core.ops.unix_now())
var plain = find_alerts(
    world.rig.c.core, world.enrolled, station.enrollment, station.log, station.unhealthy, station.xcode, seams, station.reads, Thresholds()
)
assert_equal(len(plain[0]), len(found.alerts))

var seen = observe_alerts(
    book, world.rig.c.core, world.enrolled, station.enrollment, station.log, station.unhealthy, station.xcode, seams, station.reads
)
assert_equal(len(of_kind(seen, Kind.HALT)), 1)

var listed = list_alerts(
    book, world.rig.c.core, world.enrolled, station.enrollment, station.log, station.unhealthy, station.xcode, seams, station.reads, caller(), ListAlertsRequest()
)
var halts = 0
for i in range(len(listed.alerts)):
    if listed.alerts[i].kind.value == AlertKind.ALERT_KIND_HALT:
        halts += 1
assert_equal(halts, 1)

var refused = 0
try:
    _ = list_alerts(
        book, world.rig.c.core, world.enrolled, station.enrollment, station.log, station.unhealthy, station.xcode, seams, station.reads, Caller.ci(), ListAlertsRequest()
    )
except why:
    refused = why.number
    assert_equal(why.refusal().value, AlertsRefusal.ALERTS_REFUSAL_FORBIDDEN)
assert_equal(refused, AlertsRefusal.ALERTS_REFUSAL_FORBIDDEN)
```

### The repair cordon and the operator's notes

A critical hardware alert cordons its host for repair: `cordon_for_repair` stores one repair run of the coordinator's for the host
(`repair_run`), audited `maintenance_schedule`, and notes the host's log with `repair_note`; `cordons` says which alerts do:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_proto.host_health import HostHealth
from hostkeeper_proto.operator import AlertSeverity
from hostkeeper_coordinator_maintenance.maintenance_runs import new_id
from hostkeeper_coordinator_store.maintenance_runs import Run
from hostkeeper_coordinator_alerts.alerts import Observed
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.repair import cordon_for_repair, cordons, repair_note, repair_run
from hostkeeper_coordinator_alerts.testing_alerts import facts_of
from hostkeeper_coordinator_alerts.testing_notes import FINDING, NAMED, NOW, NoteRig, alert_of_kind, host

var critical = Optional[Int](AlertSeverity.ALERT_SEVERITY_CRITICAL)
var warning = Optional[Int](AlertSeverity.ALERT_SEVERITY_WARNING)
assert_true(cordons(alert_of_kind(Kind.HARDWARE_FAULT, "memory", critical, ["sel:1"])))
assert_true(not cordons(alert_of_kind(Kind.HARDWARE_FAULT, "cpu", warning, ["sel:1"])))
assert_true(not cordons(alert_of_kind(Kind.UNEXPECTED_REBOOT, "host", critical, ["sel:1"])))

var rig = NoteRig()
var fault = alert_of_kind(Kind.HARDWARE_FAULT, "memory", critical, ["sel:1"])
fault.subject.finding = String(FINDING)
var seen = List[Observed]()
seen.append(Observed(fault.copy(), NOW))
var facts = facts_of(List[Record](), Optional[HostHealth]())
cordon_for_repair(rig.rig.farm.world.rig.c.core, rig.rig.farm.world.enrolled, rig.station.log, seen, facts)

var id = new_id(List[Run](), NOW)
var held = rig.runs()
assert_equal(len(held), 1)
assert_true(held[0] == repair_run(id, host("d1"), "", "repair: " + String(NAMED), NOW))
assert_equal(len(rig.scheduled()), 1)

var note = repair_note(host("d1"), id, fault, NOW, "b7")
assert_equal(note.about, "sel:1")
assert_equal(note.code, "note")
assert_equal(note.raw, "repair " + id + " " + String(NAMED))
assert_equal(len(rig.repair_notes("d1")), 1)

cordon_for_repair(rig.rig.farm.world.rig.c.core, rig.rig.farm.world.enrolled, rig.station.log, seen, facts)
assert_equal(len(rig.runs()), 1)
```

An operator acknowledges an alert (`acknowledge_alert`) or rebaselines a host's capacity (`rebaseline_host`) with notes, each with its
audit entry and its note in the host's log; the notes are trimmed and bounded (`notes_of`), a finding is bounded too (`finding_of`),
and the severity an alert goes out with is its own, else its kind's (`alert_severity`); a caller that is not an operator is refused:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_proto.alert_notes import AcknowledgeAlertRequest, RebaselineHostRequest
from hostkeeper_proto.operator import AlertsRefusal
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.notes import acknowledge_alert, alert_severity, finding_of, notes_of, rebaseline_host
from hostkeeper_coordinator_alerts.testing_alerts import one_record
from hostkeeper_coordinator_alerts.testing_notes import FINDING, NOTES, NOW, NoteRig, alert_of_kind, dimm, short_baseline
from hostkeeper_coordinator_alerts.thresholds import Thresholds

assert_equal(notes_of("  replaced DIMM D1 \n"), "replaced DIMM D1")
assert_equal(finding_of("memory_uncorrectable/DIMM D1"), "memory_uncorrectable/DIMM D1")
var refused = 0
try:
    _ = notes_of("   ")
except why:
    refused = why.number
assert_equal(refused, AlertsRefusal.ALERTS_REFUSAL_NOTES_REQUIRED)
assert_equal(alert_severity(alert_of_kind(Kind.HARDWARE_FAULT, "memory", Optional[Int](), ["sel:1"])), "warning")

var rig = NoteRig()
rig.write("d1", one_record(dimm("sel:1", NOW - 60, "DIMM D1")))
var seams = rig.rig.farm.world.group_seams()
var done = acknowledge_alert(
    rig.rig.farm.world.rig.c.core,
    rig.rig.farm.world.enrolled,
    rig.station.enrollment,
    rig.station.log,
    rig.station.unhealthy,
    rig.station.xcode,
    seams,
    rig.station.reads,
    Thresholds(),
    caller(),
    AcknowledgeAlertRequest("d1", String(FINDING), String(NOTES)),
)
assert_equal(done.entry.value().reason.value(), String(NOTES))
assert_equal(len(rig.notes()), 1)

rig.baselines.put("d1", short_baseline())
var rebased = rebaseline_host(
    rig.rig.farm.world.rig.c.core,
    rig.rig.farm.world.enrolled,
    rig.station.log,
    rig.baselines,
    rig.station.reads,
    caller(),
    RebaselineHostRequest("d1", String(NOTES)),
)
assert_true(Bool(rebased.entry))
assert_true(rig.baselines.get("d1").value().confirmed)
```

### The small types

The thresholds the flags of the coordinator set (`AlertFlags`, refused when the silence or the unhealthy bound is 0), the places of the
log, the facts of the enrollment and the plain values the observation passes on:

```mojo
from std.testing import assert_equal, assert_true
from hostkeeper_proto.host_health import HardwareEvent
from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig
from hostkeeper_coordinator_alerts.alert_rows import AlertRowsFailure, Key, Noted
from hostkeeper_coordinator_alerts.alerts import Alert
from hostkeeper_coordinator_alerts.baseline import Disk, Nic, Slot
from hostkeeper_coordinator_alerts.baseline_judge import Judged, Judgment, judge
from hostkeeper_coordinator_alerts.baseline_store import BaselineFailure, RebaselineError
from hostkeeper_coordinator_alerts.book import Seen
from hostkeeper_coordinator_alerts.enrollment_facts import EnrollmentFacts, Waiting
from hostkeeper_coordinator_alerts.hardware_calls import HardwareRefused, write_hardware_events
from hostkeeper_coordinator_alerts.hardware_log import LogFailure
from hostkeeper_coordinator_alerts.hardware_record import Place
from hostkeeper_coordinator_alerts.alerts import Subject
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_alerts import HealthFacts
from hostkeeper_coordinator_alerts.maintenance_alerts import Rebooting
from hostkeeper_coordinator_alerts.observe import Found, Reads
from hostkeeper_coordinator_alerts.testing_baseline import NOW
from hostkeeper_coordinator_alerts.testing_hardware import Broken, event, health, host
from hostkeeper_coordinator_alerts.testing_judge import HOST_KIB, confirmed
from hostkeeper_coordinator_alerts.testing_baseline import capacity
from hostkeeper_coordinator_alerts.thresholds import AlertFlags, Thresholds
from hostkeeper_coordinator_alerts.updates import Due

var flags = AlertFlags()
assert_equal(flags.thresholds(), Thresholds())
assert_true(not flags.refused())
flags.alert_silent_host_secs = 0
assert_true(flags.refused())

assert_equal(Place(100, "host-a", "sel:1").token(), "100.host-a.sel:1")
assert_equal(LogFailure("the disk is gone").why, "the disk is gone")
assert_equal(AlertRowsFailure("no rows").why, "no rows")
assert_equal(BaselineFailure("no baselines").why, "no baselines")
assert_true(RebaselineError.no_baseline() == RebaselineError.no_baseline())
assert_equal(Noted(100, True), Noted(100, True))
assert_equal(Key("halt", "web", "n1").service, "web")
assert_equal(Seen(Subject.of(Kind.HALT), 5).first_unix, 5)
assert_equal(HardwareRefused(4).number, 4)
assert_equal(String(HardwareRefused(4)), "refused 4")

var rig = GroupsRig()
var events = List[HardwareEvent]()
events.append(event("e1"))
var failure = String()
try:
    write_hardware_events(rig.c.core, FakeEnrolled(), Broken(), host("host-a"), health(events^))
except why:
    failure = String(why)
assert_equal(failure, "the hardware event log could not be written: the disk is gone")

var modules = Slot("DIMM D1", 2)
var drive = Disk("sda", 5, 6)
var link = Nic("eno1", 1000)
assert_equal(modules.locator, "DIMM D1")
assert_equal(drive.size_bytes, 5)
assert_equal(link.speed_mbps, 1000)
var input = Judged()
input.boot_id = "b1"
var judgment: Judgment = judge(confirmed(capacity(HOST_KIB)), input, NOW)
assert_equal(judgment.next.boot_id, "b1")

var request = Waiting("ab", 5, Optional[String]("d1"), False, Optional[String]())
assert_equal(String(request), "Waiting(ab, posted 5)")
var facts = EnrollmentFacts()
facts.waiting.append(request^)
assert_equal(len(facts.waiting), 1)
var stored = Rebooting("run-1", "h1", "alpha")
assert_equal(stored.run_id, "run-1")
var found = Found(List[Alert](), 5, HealthFacts())
assert_equal(found.unix, 5)
assert_equal(len(Reads().refusing), 0)
assert_true(not Due().groups)
```
