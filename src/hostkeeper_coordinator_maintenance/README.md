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

## A group's settings

A group that names no maintenance key reads every default, and a Mac's `return_secs` is longer than a Linux host's:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_wire import Platform

from hostkeeper_coordinator_store.policy_maintenance import Maintenance

from hostkeeper_coordinator_maintenance.maintenance_effective import effective, effective_of
from hostkeeper_coordinator_maintenance.testing import web_group

var group = web_group()
var table = Maintenance()
assert_equal(effective(group, Platform.DARWIN_ARM64).return_secs, 3600)
assert_equal(effective(group, Platform.LINUX_X86_64).return_secs, 1200)
assert_equal(effective(group, Platform.LINUX_X86_64).batch, 1)
assert_equal(effective_of(Maintenance(), Platform.LINUX_X86_64).return_secs, 1200, "a host in no group reads every default")
table = Maintenance()
table.drain_deadline_secs = 90
assert_equal(effective_of(table, Platform.LINUX_X86_64).drain_deadline_secs.value(), 90)
```

## The runs the store keeps

A run's kinds, steps, skips and acts each have a proto value, and a proto kind reads back as the kind it stands for (`kind_proto`,
`kind_from_proto`, `step_proto`, `skip_proto`, `act_proto`, `step_may_start`):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_proto.agent_maintenance import MaintainAction, MaintenanceKind
from hostkeeper_proto.operator_maintenance import MaintenanceHostStep, MaintenanceSkip
from hostkeeper_coordinator_store.maintenance_runs import Act, Skip, Step
from hostkeeper_coordinator_store.maintenance_runs import Kind as Run_Kind
from hostkeeper_coordinator_maintenance.maintenance_runs import (
    act_proto, kind_from_proto, kind_proto, skip_proto, step_may_start, step_proto,
)

assert_equal(kind_proto(Run_Kind.XCODE).value, MaintenanceKind.MAINTENANCE_KIND_XCODE)
assert_true(kind_from_proto(kind_proto(Run_Kind.REPAIR)).value() == Run_Kind.REPAIR)
assert_false(Bool(kind_from_proto(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_UNSPECIFIED))))
assert_equal(step_proto(Step.NOT_BACK).value, MaintenanceHostStep.MAINTENANCE_HOST_STEP_NOT_BACK)
assert_equal(skip_proto(Skip.HELD).value, MaintenanceSkip.MAINTENANCE_SKIP_HELD)
assert_equal(act_proto(Act.PUT_BACK).value, MaintainAction.MAINTAIN_ACTION_PUT_BACK)
assert_true(step_may_start(Step.WAITING) and step_may_start(Step.DEFERRED))
assert_false(step_may_start(Step.APPLYING))
```

A host's turn is ordered by an id that names the run and how many times the host was offered its turn again; an operator's retry or
put back is queued as a newer try of that order, and a done host bakes while its healthy heartbeats are fewer than its group's
`bake_beats` (`order_id_of`, `order_id`, `next_order_id`, `queue`, `refused`, `shown_step`, `put_back_undrained`,
`put_back_before_drain`, `bakes`):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_coordinator_store.maintenance_runs import Act, Step
from hostkeeper_coordinator_maintenance.maintenance_runs import (
    bakes, next_order_id, order_id, order_id_of, put_back_before_drain, put_back_undrained, queue, refused,
    shown_step,
)
from hostkeeper_coordinator_maintenance.testing import host

var turn = host("h1", "web", Step.STAGING, 0)
assert_equal(order_id_of("run-1-1", 0), "maintain-run-1-1")
assert_equal(order_id_of("run-1-1", 2), "maintain-run-1-1-3")
assert_equal(order_id(turn, "run-1-1"), "maintain-run-1-1")
turn.step = Step.DEFERRED
assert_equal(next_order_id(turn, "run-1-1"), "maintain-run-1-1-2")

queue(turn, Act.RETRY)
assert_equal(turn.order_try, 2)
assert_true(turn.queued.value() == Act.RETRY)

var staged = host("h2", "web", Step.STAGING, 0)
assert_false(refused(staged))
assert_equal(shown_step(staged), "staging")
staged.reason = "busy: another turn"
assert_true(refused(staged))
assert_equal(shown_step(staged), "refused")

put_back_undrained(staged, 70)
assert_true(staged.step == Step.DONE)
assert_equal(staged.since_unix, 70)
assert_true(put_back_before_drain(staged))
assert_false(put_back_before_drain(host("h3", "web", Step.DONE, 0)))

var done = host("h4", "web", Step.DONE, 0)
done.baked_beats = 1
assert_true(bakes(done, 2))
assert_false(bakes(done, 1))
```

A run stands in one state at a time, a cancelled run shows the turns that had not started as not reached, and a repair run holds its
host (`state_at`, `RunState`, `ended_at`, `window_ended`, `halted_groups`, `holds_turn`, `holds_for_repair`, `shown`, `cancel`):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_proto.operator_maintenance import MaintenanceState
from hostkeeper_coordinator_store.maintenance_runs import Step
from hostkeeper_coordinator_store.maintenance_runs import Kind as Run_Kind
from hostkeeper_coordinator_maintenance.maintenance_runs import (
    RunState, cancel, ended_at, halted_groups, holds_for_repair, holds_turn, shown, state_at, window_ended,
)
from hostkeeper_coordinator_maintenance.testing import NOW, add, host, run

var r = run("run-1-1")
add(r, "host-a", "web", Step.WAITING, 0)
add(r, "host-b", "web", Step.APPLYING, 3)
r.window_start_unix = 200
r.window_end_unix = 1_000
assert_equal(state_at(r, 199).state.value, MaintenanceState.MAINTENANCE_STATE_SCHEDULED)
assert_equal(state_at(r, 200).state.value, MaintenanceState.MAINTENANCE_STATE_RUNNING)
assert_false(window_ended(r, 999))
assert_true(window_ended(r, 1_000))
assert_false(ended_at(r, 1_000), "a host is in its turn")
assert_true(holds_turn(r, "host-a", 999))
assert_false(holds_turn(r, "host-z", 999))

r.hosts[1].step = Step.HALTED
r.hosts[1].host_group = "db"
var groups = halted_groups(r)
assert_equal(len(groups), 1)
assert_equal(groups[0], "db")
var halted: RunState = state_at(r, 500)
assert_equal(halted.state.value, MaintenanceState.MAINTENANCE_STATE_HALTED)

cancel(r, 1_234)
assert_equal(r.cancelled_unix.value(), 1_234)
assert_true(r.hosts[0].step == Step.NOT_REACHED)
var state_ended = state_at(r, NOW)
assert_equal(state_ended.state.value, MaintenanceState.MAINTENANCE_STATE_CANCELLED)
assert_equal(state_ended.at, 1_234)
assert_true(ended_at(r, NOW))
assert_false(holds_turn(r, "host-a", NOW))

var waiting = run("run-1-2")
waiting.window_end_unix = 100
var unstarted = host("h1", "web", Step.WAITING, 5)
assert_true(shown(waiting, unstarted, 100).step == Step.NOT_REACHED)
assert_true(shown(waiting, unstarted, 99).step == Step.WAITING)

var repair = run("run-r")
repair.kinds.append(Run_Kind.REPAIR)
add(repair, "host-a", "web", Step.HALTED, 0)
assert_true(holds_for_repair(repair, "host-a"))
assert_false(holds_for_repair(repair, "host-b"))
repair.hosts[0].step = Step.DONE
assert_false(holds_for_repair(repair, "host-a"))
```

A run's id is `run-<unix>-<n>` for the smallest `n` no run holds, and only the oldest ended runs are dropped once more than `MAX_RUNS`
are kept (`new_id`, `prune`):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_coordinator_store.maintenance_runs import MAX_RUNS, Run
from hostkeeper_coordinator_maintenance.maintenance_runs import new_id, prune
from hostkeeper_coordinator_maintenance.testing import NOW, numbered, run

var taken = List[Run]()
assert_equal(new_id(taken, NOW), "run-1900000000-1")
taken.append(run("run-1900000000-1"))
assert_equal(new_id(taken, NOW), "run-1900000000-2")

var runs = List[Run]()
for n in range(MAX_RUNS + 2):
    runs.append(numbered(n, n != 0))
prune(runs, NOW)
assert_equal(len(runs), MAX_RUNS)
assert_equal(runs[0].id, "run-0", "a run that has not ended stays")
assert_equal(runs[1].id, "run-3", "the oldest ended runs go")
```

## What a Mac must report

A Mac whose report shows a device-management conflict, no ready update account or FileVault not off is left out of `macos`, in that
order, and a major upgrade counts as due only where the group allows one (`macos_skip`, `counts_as_due`, `show_counted_due_in`,
`show_counted_due`):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from proto_codec import decode_proto
from hostkeeper_proto.agent_maintenance import FileVaultState, MacUpdateFacts, MaintenanceReport
from hostkeeper_proto.operator import Host
from hostkeeper_decide.ordered import SMap
from hostkeeper_coordinator_store.maintenance_runs import Skip
from hostkeeper_coordinator_maintenance.maintenance import Kept
from hostkeeper_coordinator_maintenance.maintenance_mac import (
    counts_as_due, macos_skip, show_counted_due, show_counted_due_in,
)
from hostkeeper_coordinator_maintenance.testing import clean_mac, mac_report, major_macos, minor_macos
from hostkeeper_daemon_maintenance.collect_proto import new_report

assert_true(macos_skip(Optional[Kept]()).value() == Skip.NO_UPDATE_ACCOUNT)
assert_false(Bool(macos_skip(Optional[Kept](Kept(mac_report(Optional[MacUpdateFacts](clean_mac())))))))

var conflicted = clean_mac()
conflicted.mdm_conflicts.append("profile")
assert_true(
    macos_skip(Optional[Kept](Kept(mac_report(Optional[MacUpdateFacts](conflicted^))))).value() == Skip.MDM_CONFLICT
)
var vault = clean_mac()
vault.filevault = FileVaultState(FileVaultState.FILE_VAULT_STATE_ON)
assert_true(
    macos_skip(Optional[Kept](Kept(mac_report(Optional[MacUpdateFacts](vault^))))).value() == Skip.FILEVAULT_NOT_READY
)

assert_true(counts_as_due(minor_macos(), False))
assert_false(counts_as_due(major_macos(), False))
assert_true(counts_as_due(major_macos(), True))

var report = new_report()
report.due.append(minor_macos())
report.due.append(major_macos())
var shown_one = decode_proto[Host](List[UInt8]())
shown_one.maintenance = Optional[MaintenanceReport](report.copy())
show_counted_due_in(shown_one, False)
assert_equal(len(shown_one.maintenance.value().due), 1)

var hosts = List[Host]()
var web = decode_proto[Host](List[UInt8]())
web.host_group = "web"
web.maintenance = Optional[MaintenanceReport](report.copy())
hosts.append(web^)
var db = decode_proto[Host](List[UInt8]())
db.host_group = "db"
db.maintenance = Optional[MaintenanceReport](report.copy())
hosts.append(db^)
var allowed = SMap[Bool]()
allowed.put("web", True)
show_counted_due(hosts, allowed)
assert_equal(len(hosts[0].maintenance.value().due), 2)
assert_equal(len(hosts[1].maintenance.value().due), 1)
```

## The value of `--macos-update-via`

`daemon` is the one way this build takes; `apple-business` is refused with its reason (`update_via`, `MacosUpdateVia`):

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_maintenance.config_maintenance import (
    APPLE_BUSINESS, MacosUpdateVia, UpdateViaRefused, update_via,
)

assert_true(update_via("daemon") == MacosUpdateVia.DAEMON)
var why = String("no refusal")
try:
    _ = update_via(String(APPLE_BUSINESS))
except refused:
    why = String(refused)
assert_true(why.startswith("apple-business is not built"))
try:
    _ = update_via("mdm")
except refused:
    assert_true(refused == UpdateViaRefused("only daemon is taken"))
```

## Xcode

A group that keeps `xcode_keep` releases is planned, for a Mac, as the newest of the store's archives: the default is the newest kept
release (or the one the group names), an older release the Mac has in its own directory is to be removed, and the release the Mac
lacks is the item due (`plan`, `Plan`, `XcodeOrder`, `entry_of`, `check_order`):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_proto.agent_maintenance import InstalledXcode, MaintenanceKind
from hostkeeper_coordinator_store.policy_maintenance import Maintenance
from hostkeeper_coordinator_xcode.testing_store import archive
from hostkeeper_coordinator_xcode.xcode_store import Archive
from hostkeeper_coordinator_maintenance.maintenance_xcode import Plan, check_order, entry_of, plan

var archives = List[Archive]()
archives.append(archive("27.1", "27A10", "a"))
archives.append(archive("27.2", "27B52", "b"))
archives.append(archive("25.0", "25A00", "c"))

var table = Maintenance()
table.xcode_keep = 2

var installed = List[InstalledXcode]()
installed.append(InstalledXcode("27.2", "27B52", "/Applications/Xcode-27.2.app", True, False))
installed.append(InstalledXcode("25.0", "25A00", "/Applications/Xcode-25.0.app", False, False))
var made: Plan = plan(table, archives, installed)
assert_equal(len(made.kept), 2)
assert_equal(made.default.value().sha256, archives[1].sha256)
assert_equal(len(made.remove), 1, "25.0 is older than the oldest kept release")
assert_equal(made.remove[0], "25.0")
assert_equal(made.due.value().to, "27.1")
assert_equal(made.due.value().kind.value, MaintenanceKind.MAINTENANCE_KIND_XCODE)
assert_false(made.is_empty())

var order = made.order().value().copy()
assert_equal(len(order.entries), 2)
assert_equal(order.entries[0].version, "27.2")
assert_equal(order.default.value(), "27.2")

assert_true(plan(Maintenance(), archives, installed).is_empty())
assert_false(Bool(plan(Maintenance(), archives, installed).order()))

var check = check_order(archives[0])
assert_equal(len(check.entries), 1)
assert_equal(check.entries[0].sha256, entry_of(archives[0]).sha256)
assert_equal(len(check.remove), 0)
assert_false(Bool(check.default))
```

Only a Mac whose report the coordinator keeps is due an Xcode, and a report lists at most `MAX_DUE` items and counts the rest as left
out (`due_of`, `add_due`):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_proto.agent_maintenance import MaintenanceKind
from hostkeeper_wire import Platform
from hostkeeper_decide.host import Node
from hostkeeper_coordinator_store.policy_maintenance import Maintenance
from hostkeeper_coordinator_xcode.testing_store import archive
from hostkeeper_coordinator_xcode.xcode_store import Archive
from hostkeeper_daemon_maintenance.collect_proto import new_due, new_report
from hostkeeper_coordinator_maintenance.maintenance import Kept
from hostkeeper_coordinator_maintenance.maintenance_xcode import add_due, due_of

var archives = List[Archive]()
archives.append(archive("27.2", "27B52", "b"))
var table = Maintenance()
table.xcode_keep = 1

var mac = Node("storage", Platform.DARWIN_ARM64, 0)
var linux = Node("storage", Platform.LINUX_X86_64, 0)
assert_false(Bool(due_of(mac, Optional[Kept](), table, archives)), "no report is kept")
assert_false(Bool(due_of(linux, Optional[Kept](Kept(new_report())), table, archives)), "not a Mac")
assert_equal(due_of(mac, Optional[Kept](Kept(new_report())), table, archives).value().to, "27.2")

var report = new_report()
var due = new_due(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_XCODE), "27.1", "27.2", False, "27B52", False)
for n in range(12):
    add_due(report, new_due(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS), "", "", False, "item-" + String(n), False))
assert_equal(len(report.due), 12)
assert_equal(report.due_left_out, 0)
add_due(report, due.copy())
assert_equal(len(report.due), 12)
assert_equal(report.due_left_out, 1)
```

The store keeps each release a Mac reports installed, and reads as what it holds (`xcodes_installed`, `xcode_archives`,
`require_archive`, `ArchiveRefused`):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_proto.agent_maintenance import InstalledXcode
from hostkeeper_proto.operator_maintenance import MaintenanceRefusal
from hostkeeper_wire import Platform
from hostkeeper_coordinator_xcode.testing_service import Farm, FarmXcode
from hostkeeper_coordinator_xcode.testing_store import remove_tree
from hostkeeper_coordinator_xcode.xcode_known import MemoryReleases, NoXcodeStore
from hostkeeper_coordinator_maintenance.maintenance_xcode import (
    ArchiveRefused, require_archive, xcode_archives, xcodes_installed,
)
from hostkeeper_coordinator_maintenance.testing_decide import Basis, mac_report

var farm = Farm()
var held = farm.add("27.2", "27B52")
assert_equal(len(xcode_archives(farm.xcode).value()), 1)
require_archive(farm.xcode, held.sha256)

var invalid = ArchiveRefused(0)
try:
    require_archive(farm.xcode, "0" * 64)
except refused:
    invalid = refused.copy()
assert_true(invalid == ArchiveRefused(MaintenanceRefusal.MAINTENANCE_REFUSAL_INVALID_REQUEST))
assert_equal(String(invalid), "ArchiveRefused(" + String(MaintenanceRefusal.MAINTENANCE_REFUSAL_INVALID_REQUEST) + ")")

var bare = FarmXcode(MemoryReleases(), NoXcodeStore())
assert_equal(len(xcode_archives(bare).value()), 0, "no store holds nothing")

var basis = Basis()
var running = List[InstalledXcode]()
running.append(InstalledXcode("27.1", "27A10", "/Applications/Xcode-27.1.app", True, False))
basis.hear("m1", mac_report(running), platform=Platform.DARWIN_ARM64)
var installed = xcodes_installed(basis.fleet, basis.kept)
assert_equal(len(installed), 1)
assert_equal(String(installed[0].version), "27.1")

remove_tree(farm.dir)
assert_false(Bool(xcode_archives(farm.xcode)), "a store that cannot be read is none")
var failed = ArchiveRefused(0)
try:
    require_archive(farm.xcode, held.sha256)
except refused:
    failed = refused.copy()
assert_true(failed == ArchiveRefused(MaintenanceRefusal.MAINTENANCE_REFUSAL_STORE_FAILED))
```

The item is shown on each Mac that lacks a release, and the hosts Xcode is due on are the Macs of a group that keeps one they lack
(`show_xcode_due`, `xcode_due_hosts`):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from proto_codec import decode_proto
from hostkeeper_proto.agent_maintenance import InstalledXcode, MaintenanceReport
from hostkeeper_proto.operator import Host
from hostkeeper_wire import Platform
from hostkeeper_decide.ordered import SMap
from hostkeeper_coordinator_store.policy_maintenance import Maintenance
from hostkeeper_coordinator_xcode.testing_service import Farm
from hostkeeper_coordinator_maintenance.maintenance_xcode import show_xcode_due, xcode_due_hosts
from hostkeeper_coordinator_maintenance.testing_decide import Basis, mac_report

var farm = Farm()
_ = farm.add("27.2", "27B52")
var basis = Basis()
basis.hear("m1", mac_report(List[InstalledXcode]()), platform=Platform.DARWIN_ARM64)
basis.hear("l1", mac_report(List[InstalledXcode]()), platform=Platform.LINUX_X86_64)
var tables = SMap[Maintenance]()
var table = Maintenance()
table.xcode_keep = 1
tables.put("web", table^)

var ids: List[String] = ["m1", "l1"]
var hosts = List[Host]()
for i in range(len(ids)):
    var shown = decode_proto[Host](List[UInt8]())
    shown.node_id = ids[i].copy()
    shown.host_group = "web"
    shown.maintenance = Optional[MaintenanceReport](mac_report(List[InstalledXcode]()))
    hosts.append(shown^)
show_xcode_due(farm.xcode, basis.fleet, basis.kept, tables, hosts)
assert_equal(len(hosts[0].maintenance.value().due), 1)
assert_equal(hosts[0].maintenance.value().due[0].to, "27.2")
assert_equal(len(hosts[1].maintenance.value().due), 0)

farm.world.enrolled.enroll("m1", "storage", "web")
farm.world.enrolled.enroll("l1", "storage", "web")
var due = xcode_due_hosts(farm.xcode, farm.world.enrolled, basis.fleet, basis.kept, tables)
assert_equal(len(due), 1)
assert_equal(due[0].as_str(), "m1")
assert_equal(len(xcode_due_hosts(farm.xcode, farm.world.enrolled, basis.fleet, basis.kept, SMap[Maintenance]())), 0)
```

## The decision

What a heartbeat answers a host about the runs is decided over a `View` of its group, the ops state, the fleet and the kept reports
(`decide`, `Verdict`, `View`, `Hold`, `Ordered`, `Turn`, `TurnGroup`, `turn`, `turn_group`, `offered`, `repairs`, `ordered`,
`places_of`, `package_skip`, `Skipping`). Here a group of batch 1 has two hosts waiting, and the first is started:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_wire import HostId
from hostkeeper_coordinator_store.holds import HoldMark, HoldScope
from hostkeeper_coordinator_store.maintenance_runs import Kind, Skip, Step
from hostkeeper_coordinator_store.ops_state import Exclusion
from hostkeeper_coordinator_maintenance.decide_maintenance import (
    Hold, Skipping, Turn, Verdict, decide, offered, ordered, package_skip, places_of, repairs, turn, turn_group,
)
from hostkeeper_coordinator_maintenance.testing_decide import Basis, ORDER, RUN, UNIX, ids, linux_only, scheduled, table

var b = Basis()
b.policy = table(1, 0)
scheduled(b, ids("h1", "h2"), "web", linux_only())
var h1 = HostId.parse("h1")
var h2 = HostId.parse("h2")

assert_equal(turn(b.state.maintenance_runs, b.kept, h1, UNIX).kind, Turn.WAITING)
assert_equal(turn(b.state.maintenance_runs, b.kept, HostId.parse("h9"), UNIX).kind, Turn.NONE)
assert_true(offered(b.state.maintenance_runs[0].hosts[0]))
assert_false(repairs(b.state.maintenance_runs[0].hosts[0]))
assert_equal(b.view().group_of("h1"), "web")

var verdict: Verdict = decide(b.view(), b.state, b.fleet, b.kept, h1)
assert_equal(verdict.kind, Verdict.START)
assert_equal(verdict.ordered.value().order_id, String(ORDER))
var sent = ordered(
    b.view(), b.fleet, b.kept, b.state.maintenance_runs[0], b.state.maintenance_runs[0].hosts[0], String(ORDER)
)
assert_equal(sent.value().run_id, String(RUN))
assert_equal(sent.value().host_group, "web")
assert_equal(sent.value().order_try, 1)
assert_equal(len(sent.value().maintain.kinds), 1)

assert_true(b.starts("h1"))
var open_turn = turn_group(b.state, b.kept, h1, UNIX).value().copy()
assert_equal(open_turn.group, "web")
assert_false(open_turn.waits)
assert_true(turn_group(b.state, b.kept, h2, UNIX).value().waits)
assert_equal(places_of(b.state.maintenance_runs, "web", 0), 1)
assert_equal(b.verdict("h2").kind, Verdict.WAITS)
assert_equal(String(Hold.HALTED), "Halted", "a hold is named as the Rust writes its variant in the log")
assert_true(Hold.QUIET != Hold.WINDOW)

b.state.excluded.append(Exclusion("db", "h1", "broken"))
assert_true(package_skip(b.state, "h1", "web").value() == Skip.EXCLUDED)
b.state.holds.append(HoldMark("web", HoldScope.fleet(), "held", "operator", 0))
assert_true(package_skip(b.state, "h1", "web").value() == Skip.HELD)
var skipping = Skipping(String(RUN), "web", Skip.NO_UPDATE_ACCOUNT)
assert_true(skipping.why == Skip.NO_UPDATE_ACCOUNT)
```

What the heartbeat's report folds into the run's turn: the step the daemon names moves the turn, a refusal of the order becomes its
reason, and a done host bakes one healthy heartbeat at a time (`step_of`, `folded`, `refused`, `baked`):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_proto.agent_maintenance import MaintainRefusal, MaintenanceStep
from hostkeeper_wire import HostId
from hostkeeper_decide.ordered import SMap
from hostkeeper_coordinator_store.maintenance_runs import Step
from hostkeeper_coordinator_maintenance.decide_maintenance_fold import baked, folded, refused, step_of
from hostkeeper_coordinator_maintenance.testing_decide import (
    Basis, ORDER, RUN, UNIX, at_step, ids, linux_only, linux_report, scheduled, table,
)

assert_true(step_of(MaintenanceStep(MaintenanceStep.MAINTENANCE_STEP_WAITING)).value() == Step.STAGING)
assert_true(step_of(MaintenanceStep(MaintenanceStep.MAINTENANCE_STEP_HALTED)).value() == Step.HALTED)
assert_false(Bool(step_of(MaintenanceStep(MaintenanceStep.MAINTENANCE_STEP_UNSPECIFIED))))

var b = Basis()
b.policy = table(1, 0)
scheduled(b, ids("h1"), "web", linux_only())
b.state.maintenance_runs[0].hosts[0].step = Step.STAGING
b.state.maintenance_runs[0].hosts[0].since_unix = 10
var who = HostId.parse("h1")

b.hear("h1", at_step(MaintenanceStep.MAINTENANCE_STEP_DRAINING))
var moved = folded(b.state.maintenance_runs, b.kept.get(who), who, UNIX + 5).value().copy()
assert_true(moved.turn.step == Step.DRAINING)
assert_equal(moved.turn.since_unix, UNIX + 5)

var report = linux_report()
report.refused = Optional[MaintainRefusal](MaintainRefusal(String(RUN), String(ORDER), 1, "busy", "a package update runs"))
b.hear("h1", report^)
var reason = refused(b.state.maintenance_runs, b.kept.get(who), who, UNIX).value().copy()
assert_equal(reason.turn.reason, "busy: a package update runs")

b.state.maintenance_runs[0].hosts[0].step = Step.DONE
b.hear("h1", linux_report())
var beats = SMap[UInt32]()
beats.put("web", 2)
var counts = baked(b.state.maintenance_runs, b.fleet.node(who), who, beats, 0)
assert_equal(len(counts), 1)
assert_equal(counts[0].beats, 1)
b.state.maintenance_runs[0].hosts[0].baked_beats = 2
assert_equal(len(baked(b.state.maintenance_runs, b.fleet.node(who), who, beats, 0)), 0, "baked")
```

## The heartbeat

The engine runs over the fleet's `Core`: a heartbeat settles the turn its daemon reports, then decides and starts the next one
(`settle_maintenance`, `fold_maintenance`, `bake_maintenance`, `store_bakes`, `maintenance_next`, `start_turn`, `skip_macos`,
`order_of`, `entry`, `group_policy`). `testing_engine` drives real heartbeats of the fleet over `MaintainSeams`, the seams that wrap
another `Seams` and call the engine, with a `SharedCore` the seams and the caller share: `starts` and `tell` build both for one
heartbeat. Here each function of the engine is called on a rig of a group whose turns bake for two beats:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_proto.agent_maintenance import MaintenanceStep
from hostkeeper_wire import HostId
from hostkeeper_decide.ordered import SMap
from hostkeeper_coordinator_store.maintenance_runs import Skip, Step
from hostkeeper_coordinator_fleet.seams import MaintainNext as Maintain_Next
from hostkeeper_coordinator_maintenance.decide_maintenance import Skipping
from hostkeeper_coordinator_maintenance.decide_maintenance_fold import baked
from hostkeeper_coordinator_maintenance.maintenance_tables import group_policies
from hostkeeper_coordinator_maintenance.service_maintain import (
    FixedArchives, bake_maintenance, entry, fold_maintenance, group_policy, maintenance_next, order_of,
    settle_maintenance, skip_macos, start_turn, store_bakes,
)
from hostkeeper_coordinator_maintenance.testing_calls import GROUP, UNIX, batch_policy
from hostkeeper_coordinator_maintenance.testing_engine import (
    ORDER, RUN, at_step, linux_report, plain_ordered, scheduled, starts, steps, turn_of,
)

var policy = batch_policy(1, 0)
policy.bake_beats = 2
var hosts: List[String] = ["h1", "h2"]
var rig = scheduled(policy^, hosts^)
assert_true(starts(rig, "h1"), "a heartbeat of the first host starts its turn")
assert_equal(steps(rig)[0], "h1:staging")
assert_equal(steps(rig)[1], "h2:waiting")

var h1 = HostId.parse("h1")
assert_equal(group_policy(rig.farm.world.rig.c.core, String(GROUP)).bake_beats, 2)
assert_equal(group_policy(rig.farm.world.rig.c.core, "no such group").bake_beats, 0, "a group it does not hold reads every default")

var audited_entry = entry("maintenance_step", h1, String(GROUP), String(RUN), " drained")
assert_equal(audited_entry.by, "coordinator")
assert_equal(audited_entry.reason.value(), "run " + String(RUN) + " drained")
assert_equal(order_of(plain_ordered(String(ORDER))).order_id, String(ORDER))

rig.hear_report("h1", True, at_step(MaintenanceStep.MAINTENANCE_STEP_DRAINING))
var state = rig.farm.world.rig.c.core.fleet_state()
fold_maintenance(rig.farm.world.rig.c.core, rig.kept, state, h1)
assert_true(turn_of(rig, "h1").step == Step.DRAINING, "the step the daemon reports is stored")

rig.hear_report("h1", True, at_step(MaintenanceStep.MAINTENANCE_STEP_DONE))
settle_maintenance(rig.farm.world.rig.c.core, rig.kept, state, h1)
assert_true(turn_of(rig, "h1").step == Step.DONE)

rig.hear_report("h1", True, linux_report())
state = rig.farm.world.rig.c.core.fleet_state()
var read = rig.farm.world.rig.c.core.ops.state().maintenance_runs.copy()
var policies = group_policies(rig.farm.world.rig.c.core)
var need = SMap[UInt32]()
for i in range(len(policies)):
    need.put(policies.key_at(i), policies.value_at(i).bake_beats)
var counts = baked(read, state.fleet.node(h1), h1, need, 0)
store_bakes(rig.farm.world.rig.c.core, h1, read, counts, policies)
assert_equal(turn_of(rig, "h1").baked_beats, 1)
bake_maintenance(rig.farm.world.rig.c.core, state, h1)
assert_equal(turn_of(rig, "h1").baked_beats, 2)

var h2 = HostId.parse("h2")
assert_equal(start_turn(rig.farm.world.rig.c.core, h2, plain_ordered(String(ORDER)), UNIX).kind, Maintain_Next.ORDER)
assert_true(turn_of(rig, "h2").step == Step.STAGING)
assert_equal(start_turn(rig.farm.world.rig.c.core, h2, plain_ordered(String(ORDER)), UNIX).kind, Maintain_Next.BUSY, "h2 is in its turn")

var before = len(rig.audit())
skip_macos(rig.farm.world.rig.c.core, h2, Skipping(String(RUN), String(GROUP), Skip.MDM_CONFLICT), UNIX)
assert_equal(len(rig.audit()), before, "a turn that holds no macos is left as it is")

var archives = FixedArchives.none_held()
var next = maintenance_next(rig.farm.world.rig.c.core, rig.kept, rig.farm.world.enrolled, archives, state, HostId.parse("h9"), True, rig.farm.world.rig.c.core.now())
assert_equal(next.kind, Maintain_Next.FREE)
```

## The report kept of each host

A host's report is kept only when its agent announces the feature and the report decodes and keeps its bounds; a heartbeat with none
or a broken one is answered with the last report kept, and the reports are kept by host (`kept_of`, `settle_report`, `Kept`,
`KeptReports`, `same_report`, `lists_probe`, `lists_repair`):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_proto.agent_maintenance import MaintenanceKind
from hostkeeper_decide.testing import beat, id
from hostkeeper_coordinator_fleet.testing import web_rig, who
from hostkeeper_coordinator_maintenance.maintenance import (
    FACT, FEATURE, Kept, KeptReports, decode, kept_of, lists_probe, lists_repair, same_report, settle_report, text_of,
)
from hostkeeper_coordinator_maintenance.testing import report

var first = text_of(report(1, 1_800_000_000))
var announcing = beat("1.0")
announcing.agent_features = [String(FEATURE)]
announcing.maintenance = Optional[String](first.copy())
assert_true(Bool(kept_of(announcing)))
var silent = announcing.copy()
silent.agent_features = List[String]()
assert_false(Bool(kept_of(silent)), "an agent that does not announce the feature keeps none")

var rig = web_rig()
var kept = KeptReports()
var d1 = who("d1", "storage")
settle_report(rig.core, kept, d1, announcing)
assert_true(decode(first).value().is_due(), "a report is due when it lists an item")
assert_false(Bool(decode("not base64!")))
assert_true(same_report(kept.get(id("d1")).value().report, report(1, 1_800_000_000)))
assert_true(kept.get(id("d1")).value() == Kept(report(1, 1_800_000_000)))

var broken = announcing.copy()
broken.maintenance = Optional[String]("not base64!")
settle_report(rig.core, kept, d1, broken)
assert_equal(broken.maintenance.value(), first, "a broken report is answered with the last one kept")
assert_equal(rig.core.extras_dropped(String(FACT)), 1)
assert_false(Bool(kept.get(id("d2"))), "the reports are kept by host")

var probing = report(0, 1_800_000_000)
probing.on_demand.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_PROBE))
assert_true(lists_probe(probing))
assert_false(lists_repair(probing))
```

A kept report is shown on a host with the seconds since its last look and whether it is stale (`show_maintenance`):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from proto_codec import decode_proto
from hostkeeper_proto.operator import Host
from hostkeeper_decide.testing import id
from hostkeeper_coordinator_maintenance.maintenance import Kept, KeptReports, show_maintenance
from hostkeeper_coordinator_maintenance.testing import report

var now: UInt64 = 1_800_000_000
var kept = KeptReports()
kept.keep(id("d1"), Kept(report(1, now - 60)))
kept.keep(id("d2"), Kept(report(1, now - 7201)))
var fresh = decode_proto[Host](List[UInt8]())
show_maintenance(kept, id("d1"), fresh, now)
assert_equal(fresh.maintenance_look_age_secs.value(), 60)
assert_false(fresh.maintenance_stale)
var old = decode_proto[Host](List[UInt8]())
show_maintenance(kept, id("d2"), old, now)
assert_true(old.maintenance_stale)
var none = decode_proto[Host](List[UInt8]())
show_maintenance(kept, id("d3"), none, now)
assert_false(Bool(none.maintenance))
```

## The settings each group holds

The maintenance table of each group the desired state holds is read once and handed to the functions that ask for it; a group it does
not hold reads every default (`group_policies`, `group_tables`, `table_of`, `policy_of`):

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_decide.ordered import SMap
from hostkeeper_coordinator_store.policy import Policy
from hostkeeper_coordinator_store.policy_maintenance import Maintenance
from hostkeeper_coordinator_xcode.testing_service import Farm
from hostkeeper_coordinator_maintenance.maintenance_tables import group_policies, group_tables, policy_of, table_of

var farm = Farm()
farm.group_keeping("alpha", 2)
var tables = group_tables(farm.world.rig.c.core)
assert_equal(table_of(tables, "alpha").xcode_keep, 2)
assert_true(table_of(tables, "gamma") == Maintenance())
var policies = group_policies(farm.world.rig.c.core)
assert_equal(policy_of(policies, "alpha").maintenance.xcode_keep, 2)
assert_true(policy_of(SMap[Policy](), "alpha") == Policy())
```

## The calls

A `Schedule` request is read against its rules by `asked`, and a run id is an order id's characters (`asked`, `Asked`, `Target`,
`run_id`, `kinds_proto`, `MAX_HOST_IDS`, `invalid`, `MaintenanceRefused`, `operator_of`, `ops_refusal`):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_proto.agent_maintenance import MaintenanceKind
from hostkeeper_proto.operator_maintenance import MaintenanceRefusal
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.maintenance_runs import Kind
from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_maintenance.maintenance_service import (
    Asked, MAX_HOST_IDS, MaintenanceRefused, Target as Ask_Target, asked, invalid, kinds_proto, operator_of, ops_refusal, run_id,
)
from hostkeeper_coordinator_maintenance.testing_calls import GROUP, group_request, hosts_request, ids

var wanted_run: Asked = asked(group_request(GROUP))
assert_equal(wanted_run.target.kind, Ask_Target.GROUP)
assert_equal(wanted_run.target.group, GROUP)
assert_equal(len(wanted_run.kinds), 0)
assert_true(wanted_run.confirm)
assert_equal(asked(hosts_request(ids("d1", "d2"))).target.kind, Ask_Target.HOSTS)

var both = group_request(GROUP)
both.host_ids = ids("d1")
var refusal = MaintenanceRefused(0)
try:
    _ = asked(both)
except refused:
    refusal = refused.copy()
assert_equal(refusal.number, invalid().number)
assert_equal(refusal.refusal().value, MaintenanceRefusal.MAINTENANCE_REFUSAL_INVALID_REQUEST)
assert_equal(MAX_HOST_IDS, 32)
assert_equal(MaintenanceRefused(MaintenanceRefusal.MAINTENANCE_REFUSAL_UNKNOWN_RUN).number, MaintenanceRefusal.MAINTENANCE_REFUSAL_UNKNOWN_RUN)

assert_equal(run_id("run-1900000000-1"), "run-1900000000-1")
var bad = MaintenanceRefused(0)
try:
    _ = run_id("has space")
except refused:
    bad = refused.copy()
assert_equal(bad.number, MaintenanceRefusal.MAINTENANCE_REFUSAL_INVALID_REQUEST)

var kinds: List[Kind] = [Kind.MACOS, Kind.LINUX]
assert_equal(kinds_proto(kinds)[1].value, MaintenanceKind.MAINTENANCE_KIND_LINUX)

_ = operator_of(caller())
var forbidden = MaintenanceRefused(0)
try:
    _ = operator_of(Caller.ci())
except refused:
    forbidden = refused.copy()
assert_equal(forbidden.number, MaintenanceRefusal.MAINTENANCE_REFUSAL_FORBIDDEN)
assert_equal(
    ops_refusal(OpsError(OpsError.AUDIT_UNAVAILABLE)).number, MaintenanceRefusal.MAINTENANCE_REFUSAL_AUDIT_UNAVAILABLE
)
assert_equal(ops_refusal(OpsError(OpsError.INVALID)).number, MaintenanceRefusal.MAINTENANCE_REFUSAL_STORE_FAILED)
```

A run of a group is scheduled over the hosts that report something due, and is read back, listed and cancelled by the operator
(`maintenance_schedule`, `maintenance_get`, `maintenance_list`, `maintenance_cancel`, `run_proto`, `host_proto`); the hosts of a
run are taken by `turn_of`, and a host left out keeps why (`Seen`, `skip_of`, `turn_of`, `in_maintenance`):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_proto.operator_maintenance import (
    CancelMaintenanceRunRequest, GetMaintenanceRunRequest, ListMaintenanceRunsRequest, MaintenanceRefusal,
    MaintenanceState,
)
from hostkeeper_wire import HostId
from hostkeeper_coordinator_store.maintenance_runs import Kind, Skip, Step
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import REASON
from hostkeeper_coordinator_maintenance.maintenance_schedule import (
    Seen, in_maintenance, maintenance_schedule, skip_of, turn_of,
)
from hostkeeper_coordinator_maintenance.maintenance_service import (
    MaintenanceRefused, host_proto, maintenance_cancel, maintenance_get, maintenance_list, run_proto,
)
from hostkeeper_coordinator_maintenance.testing_calls import (
    FIRST, GROUP, HostDue, MaintRig, UNIX, group_request, hosts, linux, macos, none, same_proto,
)

var rig = MaintRig()
rig.alpha(hosts(HostDue("d1", macos()), HostDue("d2", linux()), HostDue("d3", none())))
var stored = maintenance_schedule(
    rig.farm.world.rig.c, rig.farm.world.enrolled, rig.farm.xcode, rig.kept, caller(), group_request(GROUP)
)
assert_equal(stored.run.value().id, FIRST)
assert_equal(len(stored.hosts), 2, "d3 has nothing due and is not in the run")
assert_equal(stored.entry.value().action, "maintenance_schedule")

var got = maintenance_get(rig.farm.world.rig.c, caller(), GetMaintenanceRunRequest(String(FIRST)))
assert_true(same_proto(got.run.value(), run_proto(rig.runs()[0], UNIX)))
assert_true(same_proto(got.hosts[0], host_proto(rig.runs()[0].hosts[0])))
var listed = maintenance_list(rig.farm.world.rig.c, caller(), ListMaintenanceRunsRequest(List[MaintenanceState](), 0))
assert_equal(len(listed.runs), 1)

var cancelled = maintenance_cancel(
    rig.farm.world.rig.c, caller(), CancelMaintenanceRunRequest(String(FIRST), String(REASON))
)
assert_equal(cancelled.run.value().state.value, MaintenanceState.MAINTENANCE_STATE_CANCELLED)
var ended = MaintenanceRefused(0)
try:
    _ = maintenance_cancel(rig.farm.world.rig.c, caller(), CancelMaintenanceRunRequest(String(FIRST), String(REASON)))
except refused:
    ended = refused.copy()
assert_equal(ended.number, MaintenanceRefusal.MAINTENANCE_REFUSAL_RUN_ENDED)

var seen = Seen(HostId.parse("d9"), "web")
assert_true(skip_of(seen, OpsState()).value() == Skip.NO_MAINTENANCE_V1, "no heartbeat announced the feature")
assert_false(Bool(turn_of(seen, List[Kind](), False, OpsState())), "a host not heard is not in a run")
seen.heard = True
seen.announced = True
seen.due = [Kind.LINUX]
var turn = turn_of(seen, List[Kind](), False, OpsState()).value().copy()
assert_true(turn.step == Step.WAITING)
assert_true(turn.kinds[0] == Kind.LINUX)
assert_false(in_maintenance(rig.runs(), rig.runs()[0].hosts, UNIX), "the run is cancelled")
```

A halted host's turn is retried or put back by the operator, which queues the act for the host's daemon; the note a put back writes
to the host's hardware log is built by `put_back_note` under an id made by `digest_id` (`maintenance_retry_host`,
`maintenance_put_back`, `HardwareNotes`, `NoNotes`, `PutBackNote`, `NoteFailed`, `put_back_note`, `digest_id`):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_proto.agent_maintenance import MaintenanceStep
from hostkeeper_proto.operator_maintenance import PutBackMaintenanceHostRequest, RetryMaintenanceHostRequest
from hostkeeper_wire import HostId
from hostkeeper_coordinator_store.maintenance_runs import Act, Step
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import REASON
from hostkeeper_coordinator_maintenance.maintenance_operator import (
    NoNotes, NoteFailed, PutBackNote, digest_id, maintenance_put_back, maintenance_retry_host, put_back_note,
)
from hostkeeper_coordinator_maintenance.testing_calls import (
    GROUP, MaintRig, batch_policy, group_request, linux, taking_last,
)
from hostkeeper_coordinator_maintenance.testing_engine import RUN, at_step, linux_report

var rig = MaintRig()
rig.put_group(GROUP, batch_policy(1, 0))
rig.member(GROUP, "h1")
rig.hear("h1", True, linux())
_ = rig.schedule(taking_last(group_request(GROUP)))
_ = rig.tell("h1", linux_report())
var halted = at_step(MaintenanceStep.MAINTENANCE_STEP_HALTED)
halted.run.value().halted_reason = "apply linux: exit 1"
_ = rig.tell("h1", halted^)
assert_true(rig.turn_of("h1").step == Step.HALTED)

var retried = maintenance_retry_host(
    rig.farm.world.rig.c, caller(), RetryMaintenanceHostRequest(String(RUN), "h1", String(REASON))
)
assert_equal(retried.entry.value().action, "maintenance_retry_host")
assert_true(rig.turn_of("h1").queued.value() == Act.RETRY)
assert_equal(rig.turn_of("h1").order_try, 2)
var put_back = maintenance_put_back(
    rig.farm.world.rig.c, rig.notes, caller(), PutBackMaintenanceHostRequest(String(RUN), "h1", String(REASON))
)
assert_equal(put_back.entry.value().action, "maintenance_put_back")
assert_true(rig.turn_of("h1").queued.value() == Act.PUT_BACK)
assert_equal(rig.turn_of("h1").order_try, 3)

var parts: List[String] = ["h1", "put_back", String(RUN)]
assert_equal(digest_id("note", parts), digest_id("note", parts), "the id is deterministic")
assert_equal(digest_id("note", parts).byte_length(), 5 + 32)
var note: PutBackNote = put_back_note(HostId.parse("h1"), String(RUN), "alice", "replaced DIMM D1", 1_900_000_000, "boot-1")
assert_equal(note.raw, "put_back " + String(RUN))
assert_equal(note.message, "replaced DIMM D1")
assert_equal(note.boot_id, "boot-1")
assert_true(note == put_back_note(HostId.parse("h1"), String(RUN), "alice", "replaced DIMM D1", 1_900_000_000, "boot-1"))
assert_equal(rig.notes.boot_id_of(HostId.parse("h1")), "")

var log = NoNotes()
log.write_note(HostId.parse("h1"), note.copy())
assert_equal(log.boot_id_of(HostId.parse("h1")), "")
rig.notes.down = True
var failed = NoteFailed("")
try:
    rig.notes.write_note(HostId.parse("h1"), note^)
except why:
    failed = NoteFailed(String(why))
assert_equal(failed.why, "the log is down")
```
