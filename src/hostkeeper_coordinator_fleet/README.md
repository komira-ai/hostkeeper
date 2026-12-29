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
  entering the stages it may enter by itself), `desired_groups` (`group_desired`, `of_def`: the desired state of a package in
  a host group), `clear_record` (the queue of `clear_record` orders and their verdicts) and `clear_record_call`
  (`Hosts.ClearRecord`).
- Time and tests: `clock` (the monotonic and wall clocks the coordinator reads, and the manual one a test drives),
  `testing` and `testing_halts` (the builders the tests share).
