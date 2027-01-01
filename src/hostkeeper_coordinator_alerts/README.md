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
