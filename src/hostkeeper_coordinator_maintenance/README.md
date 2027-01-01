# hostkeeper_coordinator_maintenance

The coordinator's maintenance runs in Mojo: the port of the rows of the Rust crate `hostkeeper-coordinator` that concern a host's
maintenance (a group's settings as a run reads them, the logic of the runs the store keeps, the report a host's daemon sends of
what is due on it, and what a Mac must report before it is ordered a macOS update), step H12 of [the design
page](../../docs/design/mojo-hostkeeper.md). The Rust crate stays the one a release ships; this package is built and tested beside
it. Each name is imported from the module that defines it (`from hostkeeper_coordinator_maintenance.maintenance import Kept`).

- A group's settings: `maintenance_effective` (`Effective`, `effective`, `effective_of`: every key of a group's `maintenance` table
  with its default resolved, the platform's `return_secs` included), `config_maintenance` (`update_via`, `MacosUpdateVia`: the
  value of `--macos-update-via`, which takes `daemon` alone).
- The runs the store keeps: `maintenance_runs` (the logic over the store's `Run` and `RunHost`: the proto value of each enum, a
  turn's order ids, `queue`, `put_back_undrained`, a run's `state_at`, `holds_turn`, `shown`, `cancel`, `prune`, `new_id`). The data
  and its JSON are the store's (`hostkeeper_coordinator_store.maintenance_runs`); a step's being in its turn, a repair run and its
  cordon are the fleet's (`hostkeeper_coordinator_fleet.bridge`).
- The report of a host's daemon: `maintenance` (`Kept`, `KeptReports`: the report kept of each host, `decode`, `kept_of`,
  `settle_report`: what a heartbeat's report comes to before it is answered, `show_maintenance`: the report as `Hosts.Get` shows it
  with its age and whether it is stale).
- What a Mac must report: `maintenance_mac` (`macos_skip`: why a Mac may not be ordered `macos`, `counts_as_due`,
  `show_counted_due`: a major upgrade counts as due only where the group allows one).
- The decision: `decide_maintenance` (`decide`, `Verdict`, `Hold`, `View`, `turn_group`, `package_skip`, `ordered`, `places_of`: what a
  heartbeat answers a host about the runs, over the fleet, the ops state and the kept reports), `decide_maintenance_fold` (`folded`,
  `refused`, `baked`: what the heartbeat's report folds into the run's turn), `maintenance_tables` (`group_tables`, `group_policies`:
  each group's settings as the desired state holds them).
- Xcode: `maintenance_xcode` (`plan`, `Plan`, `XcodeOrder`, `check_order`, `due_of`, `add_due`, `xcodes_installed`, `xcode_archives`,
  `require_archive`, `show_xcode_due`, `xcode_due_hosts`: which releases a Mac keeps and which it lacks).
- The calls: `maintenance_service` (`asked`: the rules of a `Schedule` request, `run_proto`, `host_proto`, `maintenance_list`,
  `maintenance_get`, `maintenance_cancel`, and `MaintenanceRefused`, the refusal as a struct over the generated `MaintenanceRefusal`),
  `maintenance_schedule` (`maintenance_schedule`: which hosts a run takes and which it leaves out, its dry run, and the run stored
  with its audit entry), `maintenance_operator` (`maintenance_retry_host`, `maintenance_put_back`, the trait `HardwareNotes` the
  put-back note is written through, `PutBackNote`, `put_back_note`).
- The heartbeat: `service_maintain` (the engine over the fleet's `Core`: `settle_maintenance` folds the step a daemon reports and
  counts a done host's bake, `maintenance_next` decides and starts a turn, `start_turn`, `skip_macos`, `order_of`, `group_policy`, and
  the trait `ArchiveSource` the Xcode archives are read through), `maintenance_seams` (`MaintainSeams`: the fleet's `Seams` that wraps
  another `Seams`, the groups', and implements the two maintenance methods over the engine; `SharedCore`: the `Core` the seams and the
  caller of a heartbeat share, a private cell, so no pointer is in a signature).
- Tests: `testing_engine` (real heartbeats of the fleet over `MaintainSeams`: `scheduled`, `tell`, `starts`, `steps`), `testing_calls` (`MaintRig`: a coordinator over the groups' world with an Xcode store, the kept reports and a recording
  hardware log, and the calls over it), `testing_decide` (`Basis`: a fleet, ops state and kept reports to decide over), `testing` (the builders the tests share: runs, hosts, groups and reports).

A refusal of a call is a struct that holds the number of the generated `MaintenanceRefusal`:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_proto.operator_maintenance import MaintenanceRefusal

from hostkeeper_coordinator_maintenance.maintenance_service import MaintenanceRefused, invalid

var refused = invalid()
assert_equal(refused.number, MaintenanceRefusal.MAINTENANCE_REFUSAL_INVALID_REQUEST)
assert_equal(MaintenanceRefused(MaintenanceRefusal.MAINTENANCE_REFUSAL_UNKNOWN_RUN).number, MaintenanceRefusal.MAINTENANCE_REFUSAL_UNKNOWN_RUN)
```

A group that names no maintenance key reads every default, and a Mac's `return_secs` is longer than a Linux host's:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_wire import Platform

from hostkeeper_coordinator_maintenance.maintenance_effective import effective
from hostkeeper_coordinator_maintenance.testing import web_group

var group = web_group()
assert_equal(effective(group, Platform.DARWIN_ARM64).return_secs, 3600)
assert_equal(effective(group, Platform.LINUX_X86_64).return_secs, 1200)
assert_equal(effective(group, Platform.LINUX_X86_64).batch, 1)
```

A report is kept as the standard base64 of its protobuf encoding, and is due when it lists an item:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_coordinator_maintenance.maintenance import decode, text_of
from hostkeeper_coordinator_maintenance.testing import report

var text = text_of(report(2, 1_800_000_000))
var kept = decode(text)
assert_true(kept)
assert_true(kept.value().is_due())
assert_false(Bool(decode("not base64!")))
```

There is no cryptographic code here and no pointer in a public signature.

A hold is named as the Rust writes its variant in the log, and holds compare by what they are:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_maintenance.decide_maintenance import Hold

assert_equal(String(Hold.HALTED), "Halted")
assert_true(Hold.QUIET != Hold.WINDOW)
```

A host of a scheduled run is started by its heartbeat, through the engine, one at a time by the group's batch:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_coordinator_maintenance.testing_calls import batch_policy
from hostkeeper_coordinator_maintenance.testing_engine import scheduled, starts, steps

var hosts: List[String] = ["h1", "h2"]
var rig = scheduled(batch_policy(1, 0), hosts^)
assert_true(starts(rig, "h1"))
assert_false(starts(rig, "h2"))
assert_equal(steps(rig)[0], "h1:staging")
assert_equal(steps(rig)[1], "h2:waiting")
```
