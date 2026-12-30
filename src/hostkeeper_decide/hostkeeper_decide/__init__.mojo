"""`hostkeeper_decide`: the decision of the update coordinator and its update plans, in Mojo
(docs/design/mojo-hostkeeper.md, step H6).

The port of crates/hostkeeper-coordinator's decision. Pure: it reads no clock (a time is always an argument, a count of
seconds), opens no socket and reads no file.

Modules, in the order they import each other:
  - _text.mojo, ordered.mojo : Rust's `{:?}` of a string and the name grammar; the ordered maps and sets (`BTreeMap`,
                               `BTreeSet`) the model keeps its state in.
  - consts.mojo              : the spans of time, the feature names and the limits (`fleet`, `silent`, `membership`,
                               `orders`, `force_rollback`).
  - settings.mojo            : `Canary`, `DeferBackoff`, `FailThreshold`, `Rollback`, `VersionScheme`, `FailedHosts`,
                               `GroupName`, `GroupScope`.
  - host.mojo                : `Host`, `Node`, `runs_itself`, `refused_as_update` (`fleet`, `silent`).
  - bake.mojo, defer.mojo    : `Bake`, `Found`; `Defers`.
  - plan.mojo, rollouts.mojo : `Plan`, `StageDef`, `PlanStage`, `RawStage`; `Rollout`, `Pause` (`stages`, `rollouts`).
  - selector.mojo            : `Selector` (`membership`).
  - services.mojo            : `ServiceDef`, `Services` and the rollout file's TOML (`services`).
  - desired.mojo             : `RoleLimits`, `Desired` (`desired`).
  - assignment.mojo          : `ServiceAssignments`, `Placement`, `assigned`, `effective_min_version`.
  - marks.mojo               : `HoldMark`, `HaltScope`, `Marks` (`holds`, `halt`, `fleet_groups`).
  - book.mojo                : `Order`, `OrderBook`: the orders given and the tries heard and sent (`fleet`).
  - moves.mojo, picks_state.mojo, cluster.mojo : the moves, the kept releases and what the daemons list, the cluster of
                               packages (`moving`, `picks`, `queue`).
  - fleet.mojo               : `Fleet`, the state the decision reads (`fleet`, `fleet_orders`, `fleet_groups`, `moving`).
  - decide_types.mojo        : `Gate`, `Skip`, `Why`, `Decision` and `reply_of`: what the decision says (`decide`).
  - picks.mojo               : the build picked for a host, and why none (`picks`).
  - consider.mojo            : `Considered`, `heard`, `installed_on`, `consider`: the rules before the plan (`decide`).
  - install_order.mojo       : the order a host group's packages are installed in (`install_order`).
  - stage_types.mojo         : `HostState`, `Member`, `Wait` (`stages`).
  - failed_hosts.mojo        : what a failed host does to the rest of its plan (`failed_hosts`).
  - stages.mojo              : `View`, the plan over the eligible hosts, `reach`, `current` (`stages`, `plan_memo`).
  - orderable.mojo           : whether a plan has a host it can order now (`orderable`).
  - live.mojo                : which services' rollouts are live (`live`).
  - queue.mojo               : the queue of services over the cluster, and `live_elsewhere` (`queue`, `live`).
  - plan_memo.mojo           : `elsewhere`, without the cache (`plan_memo`).
  - stage_gate.mojo          : the gate the plan puts on a host's order, `gate` and `uninstall_gate` (`stages`).
  - group_scope.mojo         : the definitions of a host group's packages (`group_scope`).
  - halt_decide.mojo         : the decision of a host a halt holds (`halt`).
  - decide.mojo              : `decide_in`, `decide_why`, `decide_marked` (`decide`).
  - testing.mojo             : the builders the tests share, and the decision wrappers over `native` (`testutil`).
"""
