# hostkeeper_coordinator_groups

The lab's layout, the host inventory, the assignment of services and the coordinator's outbound reads in Mojo: the port of the
layout, the inventory, the assignment and the reads of the Rust crate `hostkeeper-coordinator` that stand on the fleet's `Core`, step H9 of [the design page](../../docs/design/mojo-hostkeeper.md).
The Rust crate stays the one a release ships; this package is built and tested beside it. Each name is imported from the
module that defines it (`from hostkeeper_coordinator_groups.coordinator import Coordinator`).

- The coordinator: `coordinator` (`Coordinator[B]`: the fleet's `Core`, the `LayoutStore`, the job server's address and the
  `Placements` its metrics feed), `seams` (the seams to the steps after this one: `EnrolledHosts` with `NoEnrollment`, `Fetch`
  and `Origin`, and `ReadError`), `testing` and `testing_host_groups` (the rig, the operator, the fakes of the seams and the world of the host group tests).
- The host inventory: `claims` (`Claims`: what a host says about itself), `inventory_record` (the record a request asks for),
  `inventory_match` (`RecordIndex`: which record a host matches, `describe`, `mark_used`), `inventory_calls` (`add_record`,
  `list_records`, `remove_record`, `host_held`, `held_in`, `record_proto`), `inventory_update` (`update_record`),
  `inventory_open` (`open_record`, `record_window`: the window of approval), `inventory_memory` (the installed memory a record
  holds, read through the `Baselines` seam), `inventory_enrolled` (the record written for a host enrolled without one),
  `hosts` (`retire_host`, `with_clock_skew`).
- The assignment of services: `assign` (`assign`, `unassign`, `set_min_version`, `list_services`, `assign_host`),
  `group_assign` (the same calls once the coordinator holds host groups: the minimum version of a group, `Services.List` by
  group); `testing_inventory` and `testing_assign` are the support of their tests.
- The layout: `layout_store` (`LayoutStore[B]` and the `LayoutEdit` a change is made by), `layout_edit` (the changes of the
  name, the rows and the racks), `device_edit` (the changes of the network devices), `sled_edit` (the sleds, what stands on
  them, their addresses and their changes).
- The operator's `Layout` calls: `operator_layout` (`layout_get`, `layout_put_name`, `layout_add_row`, `layout_remove_row`,
  `layout_put_rack`, `layout_remove_rack`, `layout_place`, `layout_unplace`, `layout_put_device`, `layout_remove_device`,
  `layout_put_sled`, `layout_remove_sled`), `layout_proto` (the layout as `hostkeeper.operator.v1` says it, the audit actions
  and the refusals).
- The operator's host group calls: `operator_host_groups` (`host_groups_list`, `host_groups_get`, `host_groups_remove`, and the
  refusals of the group's calls), `host_group_put` (`host_groups_put`, `changed_keys`), `host_move` (`host_groups_move`),
  `host_group_proto` (a policy and a group as `hostkeeper.operator.v1` says them), `convergence_proto` (a package's
  convergence as the proto says it), `group_decide` (the store's group as the decision reads it), `group_reach` (the groups a
  call about a package reaches, and the fleet's `GroupReach` over them).
- The move of a host into a group: `moving` (the admission of a host to the plans of the group it moves into, and the end of the
  move in its record), `group_seams` (`GroupSeams`: the fleet's seams over the groups, the operations state and the
  enrollment), `facts` (`host_facts`, `approved_group`: the facts a heartbeat over gRPC is answered with).
- The operator's marks and holds: `operator_holds` (`mark_bad`, `unmark_bad`, `hold`, `unhold`).
- The operator's rollout calls: `operator_calls` (`halt`, `abort`, `exclude`, `audit_list`), `operate` (`exclude_change`: the
  one change of the operations state an exclusion is, with its cap; `operate_as`: the JSON route's `exclude`, `include`,
  `set_labels` and `clear_halt`, and `OperateError`), `group_converge` (`convergence_in`, `release_verified_in`,
  `write_record_in`: a package's convergence in a group), `operator_force` (`force`: the operator's force of a package, over the
  fleet or over the groups that list it), `group_rollouts` (`rollout_advance`, `rollout_pause`, `rollout_resume`: the operator's
  calls on a plan, over the groups that list the package or, with none, the fleet package's calls on the rollout file;
  `group_plan`). `testing_failed_hosts` holds the groups of hosts that fail an update the `failed_hosts` tests share. `testing_farm` and `testing_group_farm` are the worlds and the heartbeats the tests of
  these calls are written over.
- The prerequisites of the hosts: `prerequisites` (`HostPrerequisites`, the file of the sets read from TOML, the report a host
  sends and the set it is sent, `hear_prerequisites`, `prerequisites_for`), `testing_prerequisites` (its test support).
- The job server: `metrics_url` (`MetricsUrl`), `metrics_text` (`parse`: the three families of its metrics a host's refusals
  are read from), `placements` (`Placements`, `refusing_hosts`: the run of reads in which a host refuses jobs), `job_server`
  (`read_job_server`, `tick`, `refusing_hosts`), `text_bytes` (`is_utf8`).
- The HTTP reads: `http_get` (`ClientGet`, `ClientFetch`: one GET over komira's `http_client`, bounded in bytes and in time),
  `origin_url` (`OriginUrl`), `origin_https` (`ClientOrigin`, `https_origin`, `OriginTlsError`: the TLS client that trusts the
  roots it is given, and reads a file with the credential a private repository's origin takes).

- The repositories: `operator_repositories` (`repositories_list`, `repositories_get`, `repositories_put`, `repositories_remove`,
  `repositories_discover`, `repositories_add`, `RepositoriesRefused`), `repository_credential` (the credential file of a private
  repository), `repository_origin` (`read_file`, `FileError`, `OriginError`, `NoOrigin`: the bounded read of a small file of an
  origin), `repository_discover` (`read_repository`, `Limits`, `Found`: the descriptor and the key of a repository),
  `repository_report` (what a daemon reported of the repositories it holds, `Reports`), `repository_push` (the set a host is sent:
  `hear_repositories`, `repository_set`, `show_repositories`), `repository_serve` (what the route that serves a repository to a
  host asks of the registry and the origin: `answer_for`, `group_of`; the route itself is a later step's), `testing_repositories`
  (its test support: keyrings, a credential file, `FakeOrigin`, the heartbeats of a daemon that announces `repositories-v1`).
- The services: `service_put` (`put_service`, `remove_service`: `Services.Put` and `Services.Remove`), `service_repository`
  (`set_repository`, `package_repository`, `release_naming`), `service_health` and `service_health_hear` (what a host says of
  its services, and the seconds each has been unhealthy: `ServiceReports`, `ServiceHealth`, `hear_services`), `testing_services`
  and `testing_service_health` (their test support).
- CI's set of the desired state: `service_ci` (`ci`, `set_desired_noting`, `set_desired_verified`, `set_desired_by`,
  `set_desired_with`, `set_desired_in`: the token is checked by a `Verifier` the caller holds), `service_groups` (the same set in
  host groups: `set_desired_by_group`, `deployment_targets`), `service_set` (`Setter`, the refusals of a set), `service_errors`
  (`SetError`, `CiRefused`), `trusted_match` (the trusted publishers of a package: the entries the allow-list file stands for
  and the run each admits), `testing_ci` (a world whose CI is trusted, the text of an index, a set that carries it).

There is no cryptographic code here: the TLS client is komira's, over the roots `hostkeeper_oidc` names.

A host the enrollment store holds carries the BMC its daemon last reported, once one was kept (`KeptBmc`: the address and the MAC each in
their one spelling, and the second the coordinator accepted the report); the console's discovery reads it from the host's row:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_coordinator_groups.seams import EnrolledHosts, KeptBmc
from hostkeeper_coordinator_groups.testing import FakeEnrolled

var held = FakeEnrolled()
held.enroll("n1", "daemon", "lab")
assert_false(Bool(held.enrolled_host("n1").value().bmc))
held.keep_bmc("n1", "127.0.0.9", "0c:c4:7a:00:00:02", 1_800_000_007)
var kept = held.enrolled_host("n1").value().bmc.copy()
assert_true(Bool(kept) and kept.value() == KeptBmc("127.0.0.9", "0c:c4:7a:00:00:02", 1_800_000_007))
assert_equal(String(kept.value()), "127.0.0.9 0c:c4:7a:00:00:02 @1800000007")
```
