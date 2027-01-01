# hostkeeper_coordinator_fleet

The base of the coordinator's fleet in Mojo: the port of the leaf modules of the Rust crate `hostkeeper-coordinator` that
the fleet and its operator calls stand on, step H9 of [the design page](../../docs/design/mojo-hostkeeper.md). The Rust crate
stays the one a release ships; this package is built and tested beside it. Each name is imported from the module that
defines it (`from hostkeeper_coordinator_fleet.caller import Caller`).

- Names: `consts` (the audit actors, the audit action of a move, the most bytes of a reason, the names of the features).
- Who calls: `caller` (`Caller`, `Denied`, `TokenName`, `Operator`, `valid_reason`, `optional_reason`, `entry_proto`, the
  refusal a denied call or a failed write is answered with), `converge_types` (the types of a convergence answer),
  `release_beat` (whether a heartbeat reports a failure that is the release's fault).
- The fleet: `fleet_state` (the `Fleet` of hostkeeper_decide with the coordinator's own memory around it: `record_in`,
  `release_if_final`, the reports set aside, the aborts queued), `retries` (the reports set aside, the orders named and the
  runs of failures retried), `shared` (the fleet as a cache of the rows of a shared store), `verdicts` (the release failures
  counted toward an automatic rollback), `bridge` (the records of the store as the decision reads them: the marks, the
  halt scope, the desired state).
- What the coordinator offers: `features` (the features it advertises and the fields of an answer each gates).
- Operator calls: `acks` (the failure reports an override acknowledged), `intents` (the uninstall intents a heartbeat
  ends), `retry` (`Hosts.Retry`).
- The views of the fleet: `converge` (`converge_service`, `role_counts`: the convergence of a service over its hosts),
  `membership` (`membership`, `standing`, `members`, `account`, `deferred_count`, `host_counts_of`: who is counted, why and
  how), `convergence_of` (the convergence the status shows: the above with the hosts in repair, the picks and the halt),
  `group_converge` (`aggregate`, `scope_of`, `pair_convergence`: the convergence by host group), `pick_counts` (`pick_counts`,
  `hear_installers`), `silent` (`silent_updates`, `lost_orders`: the hosts silent mid-update, as data), `facts_state` (`Reported`:
  the facts generations hosts reported), `running` (`said`, `Kept`, `note_running`: what each host runs).
- Halts and rollbacks: `halt` (`note`, `end_ack`, `clear_if_absent`, `raise_by_operator`, `lift_by_ci`, `stops`, `decide`,
  `generations`: the raising, the clear, the lift and the scope of a halt), `halt_clear` (`clear_standing`, `past_held`,
  `lifted_entry`: the lift a `clear_halt` makes), `halt_heal` (`heal_halts`, `mend`, `RepairForce`: the halts that heal
  themselves), `group_halt` (`halt_in_groups`: a halt of a package in its host groups), `reconcile` (`plan`, `apply`,
  `reconcile`: the last good version, the bad ones and the automatic rollback), `rollouts_advance` (`advance`: a plan
  entering the stages it may enter by itself), `rollouts_plan` (`plan_in`, `plan_proto`, `queue_position`, `live_proto`,
  `wait_proto`: a plan as `hostkeeper.operator.v1` says it), `rollouts_calls` (`rollout_advance`, `rollout_pause` and
  `rollout_resume` of a service of the rollout file, and `RolloutsRefused`), `desired_groups` (`group_desired`, `of_def`: the desired state of a package in
  a host group), `clear_record` (the queue of `clear_record` orders and their verdicts) and `clear_record_call`
  (`Hosts.ClearRecord`).
- Forces: `force_call` (`force`: `Releases.Force` of a service of the rollout file), `group_force` (`force_in_groups`, `split`:
  the same for the packages of host groups, over a `GroupReach` the groups package implements), `force_targets` (`targets_of`,
  `ForceRefused`: the targets of a request and the refusals), `force_plan` (`plan`, `settled_at`: whom a force orders),
  `force_apply` (`Forcing`: the marks and entries a force writes), `force_end` (`end`, `end_by_ci`: a set of another version
  ends a force), `force_release` (`recorded`, `KeptMarks`, `KeptVersions`: the release a force records and the versions the
  registry keeps), `force_rollback` (`below_running`, `rolls_back`), `picks_release` (`pick_release_of`: a kept release as the
  pick reads it), `self_heal` (`paused`), `auto_queue` (`AutoQueue`, `Kind`: the forces the coordinator orders by itself),
  `auto_force` (`take_order_verdicts`), `restart_tracker` (`RestartTracker`, `Due`) and `readiness_restart`
  (`readiness_restarts`: the restart of a service that does not answer).
- Assignment, orders and picks: `assignment` (`apply`, `set_min_version`, `roles_of`, `assigned`: which hosts and roles a service
  is assigned to), `group_uninstall` (`order_uninstalls`, `cancel_uninstalls`, `listed_by`: the uninstalls a host group's
  change orders), `releases` (`checked`, `release_of`, `audit_reason`: the release a version is set with), `macos_resolve`
  (`sources_of`, `resolve`, `resolved`: where a Mac finds a `.pkg` named by repository and version), `picks_release`
  (`pick_release_resolved`: a release as the pick reads it once those are resolved), `order_terms` (`terms`, `typed`: the id,
  the try and the package of an update), `orders` (`Order`, `next`, `force_for`, `force_orders`, `hooked`, `forced`: the typed
  orders a host is sent) and `agent_service` (`own_beat`: an agent that is itself a service).
- The coordinator: `core` (`Core`: the fleet's state behind its lock, the stores, the services, the clock and the dropped-fact
  counts; the builders), `core_read` (the convergence of a service or of a package in the host groups, as the calls read it),
  `heartbeat` (`heartbeat`, `heartbeat_with_orders`, `answer`, `reply_to`: a heartbeat noted and answered), `heartbeat_fold`
  (the node a heartbeat makes and its fold into the fleet), `heartbeat_decision` (the decision a heartbeat is decided in
  over a shared store, and the rows it takes in), `gate_order` (the rollout gate's order and the priority the services are decided
  in), `verdict_acks` (the verdicts an agent that asks is acknowledged), `host_cert` (what a heartbeat says of the host's
  certificate, clock and trusted root), `seams` (`Seams`, `NoSeams`: what a heartbeat asks of enrollment, the host groups, the
  move and the maintenance turns, which later steps build), `wait` and `waits` (`Releases.WaitConverged`: the slots, the read,
  and the loop over a `Parker`).
- What the tunnels and the consoles share (step H13): `credential` (`Credential`, what an operator acts under, and `CredentialCheck`, the port the api
  package implements to say whether it still holds) and `stream_port` (`PollStream`, the byte stream a WebSocket runs on after its `101`
  that never waits, and `DuplexConn`, its in-memory pair of bounded queues for tests).
- Time and tests: `clock` (the monotonic and wall clocks the coordinator reads, and the manual one a test drives),
  `testing`, `testing_calls`, `testing_halts`, `testing_forces`, `testing_groups`, `testing_releases` and `testing_rollouts` (the builders the tests
  share, among them the rig: a `Core` over a fake backend on the manual clock; `testing_calls` holds what the tests that answer
  heartbeats use: the operator's calls made over the rig's stores, a host that heartbeats every 15 seconds, the legacy service
  over a definition, and the holds, labels and clears an operator makes).

A test drives the coordinator's clock by hand: a `ManualTime` starts at zero seconds on the wall clock it is given, moves both
readings only when told, and its copies share the time. A `Time` says whether a test drives it:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_coordinator_fleet.clock import ManualTime, Time

var clock = ManualTime(1_800_000_000)
var copy = clock.copy()
assert_equal(clock.elapsed_secs(), 0)
clock.advance_secs(30)
assert_equal(copy.elapsed_secs(), 30)
assert_equal(copy.unix_now(), UInt64(1_800_000_030))
assert_true(Time.manual(1_800_000_000).is_manual())
assert_false(Time.system().is_manual())
```

A host is live from the heartbeat the coordinator noted until `DOWN_AFTER` seconds later, and a host never heard is not live
(`Core.node_live`, which the consoles read to say a host is up):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_decide.consts import DOWN_AFTER
from hostkeeper_decide.testing import beat, id
from hostkeeper_coordinator_fleet.testing import ask, kbf_rig

var rig = kbf_rig()
assert_false(rig.core.node_live(id("d1"), rig.core.now()))
_ = ask(rig, "d1", "daemon", beat("1.0"))
var seen = rig.core.now()
assert_true(rig.core.node_live(id("d1"), seen + DOWN_AFTER - 1))
assert_false(rig.core.node_live(id("d1"), seen + DOWN_AFTER))
```

What an operator of a tunnel acts under is a `Credential` (a token, an API token by name or a session by key), and the api package says
whether it still holds through the port `CredentialCheck`; the bytes of a tunnel or a console run on a `PollStream`, which never waits: `DuplexConn` is its in-memory pair
for tests, each direction a queue of a fixed size.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_coordinator_fleet.credential import Credential
from hostkeeper_coordinator_fleet.stream_port import DuplexConn, POLL_WOULD_BLOCK

assert_true(Credential.api_token("ci") == Credential.api_token("ci"))
assert_false(Credential.api_token("ci") == Credential.session("ci"))

var near = DuplexConn(8)
var far = near.peer()
var dst = List[UInt8]()
assert_equal(far.try_read(dst, 4), POLL_WOULD_BLOCK)
var hello = List[UInt8]()
hello.append(104)
hello.append(105)
assert_equal(near.try_write(Span(hello)), 2)
assert_equal(far.try_read(dst, 4), 2)
assert_equal(dst[0], 104)
near.shutdown_write()
assert_equal(far.try_read(dst, 4), 0)
```
