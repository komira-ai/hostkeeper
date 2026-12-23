//! `hostkeeper-coordinator`: tells each host's updater which version to run, each service by its
//! update plan: stages of a growing share of its hosts, the hosts of a stage updating in
//! parallel under the per-role limits and minimums of the desired state, and one service's
//! rollout live at a time by default (`docs/design/rollout-update-plans.md`;
//! `docs/design/host-updates.md` for the rules a host is ordered under).
//!
//! - [`identity`]: who is calling, from the client certificate's subjectAltNames alone;
//! - [`enrollment`]: how a host gets and keeps its certificate (`Enroll`, `Poll`, `Renew`) over
//!   `hostkeeper_enrollment`'s CA and store, the start that opens them and makes the
//!   coordinator's server certificate, and what the heartbeat path asks of them (who an
//!   enrolled host's certificate names, whether it is denied, retiring or duplicate);
//! - [`desired`]: the desired state of each service, in `desired.json`, replaced atomically,
//!   with the [`registry`] of every version CI has set and its release (the digest of its
//!   package, or the record of its release index; neither orders a host anything);
//! - [`fleet`]: the last heartbeat of every host, the live and down rule, the quiet start, and
//!   what each host's last gRPC heartbeat said of its Sigstore trusted root ([`trusted_root`])
//!   and of its Mac's Full Disk Access grant (`full_disk_access`);
//! - [`acks`]: the failure reports an override of a bad version acknowledged;
//! - [`verdicts`]: the release failures heard, each counted once per host, order id and try,
//!   and the [`verdict_file`] that stores them with the verdict each host was last acknowledged,
//!   before an answer acknowledges it;
//! - [`bake`] and [`canary`]: how long an updated host holds its slot, and the hosts that go
//!   alone first (the first stage of a plan);
//! - [`stages`]: the update plan of a service: its stages over the eligible hosts, where the
//!   plan stands, and the gate it puts on a host's order (`max_updating`, `min_up`, the live
//!   rollouts across services);
//! - [`rollouts`]: where each service's plan stands as the ops store keeps it, what enters a
//!   stage by itself, and the operator's `Rollouts.Advance`, `Pause` and `Resume`;
//! - [`converge`]: whether the farm has reached the desired version, for CI to wait on;
//! - [`decide`]: the decision as a pure function of the desired state, the fleet, the host
//!   and the time: an update, an install, an uninstall, or why none;
//! - [`reconcile`]: the last good version, the bad ones, and the automatic rollback;
//! - [`holds`]: the operator's holds of a service on a host, a role or the fleet, which the
//!   gate orders nothing and the counts leave out;
//! - [`assignment`]: which services each host runs: the rollout file's roles with the operator's
//!   entries per role and host on top, the minimum versions per role and host, and the hosts
//!   ordered to uninstall a service; the uninstall intents a heartbeat ends are cleared by
//!   `intents`;
//! - `host_groups`: the stored form of the host groups (their packages, policy, generation and
//!   desired versions) and of each (group, package)'s marks, which the decision by group reads
//!   (`group_scope`: what a heartbeat is decided over, with `group_converge`, `moving` and
//!   `install_order`); [`operator_host_groups`] and [`host_move`] are the `HostGroups` calls that
//!   write them, with `group_uninstall`, the uninstall intents a change of a group writes;
//! - [`order_terms`]: the order id, try and package digest an update answer carries to an agent
//!   that announced `order-v1`, over a transport that carries typed orders (the JSON route
//!   carries no order);
//! - [`force`]: the fleet-wide fix, a hookless `force` ordered at once past the update plan,
//!   and [`orders`], the typed orders a heartbeat answer carries (`force`, `abort`,
//!   `clear_record`, `install`, `uninstall`, and `force_rollback`, the gate's update to a version
//!   below the one a host runs, from the module `force_rollback`), with [`clear_record`],
//!   `Hosts.ClearRecord`, and [`retry`], `Hosts.Retry`, which sets a host's failed report aside
//!   so it is ordered again, and [`auto_force`], the forces the coordinator orders by itself (the
//!   readiness restart and the repair of a halted host);
//! - [`operator`]: the operator's calls over the messages of `hostkeeper.operator.v1` (marks,
//!   halts, aborts, exclusions, holds, the audit log), and [`assign`], its assignment calls
//!   (`Services.Assign`, `Unassign`, `SetMinVersion`, `List`), [`service_repository`], its
//!   `Services.SetRepository`, [`operator_enrollment`], its
//!   `Enrollment.List` and `Enrollment.Approve`, and [`hosts`], its `Hosts.List` and `Hosts.Get`;
//! - [`inventory`]: the host inventory (`Enrollment.AddRecord`, `ListRecords`, `RemoveRecord`,
//!   `OpenRecord`), kept in the ops file, the match of each request `Enrollment.List` shows
//!   against it, and the approval window of a record that names a role: while it is open, a
//!   request that matches the record exactly is approved by the coordinator itself
//!   ([`enrollment`]);
//! - [`ops`]: what operators decide (exclusions, labels, halts cleared), the marks of bad and
//!   last good versions and the audit ring, in the operations file, and every change as a line of
//!   the audit file beside it (`audit_file`); the halt reports and clear generations in the halts
//!   file beside it (`ops_file`);
//! - [`operate`]: the operator actions of the JSON route `/v1/operator`, each validated before it
//!   changes the ops store;
//! - [`services`]: services as data, from the rollout file: the roles each runs on and the
//!   settings of its rollout;
//! - [`password`]: Argon2id password hashes, the length policy and the cap on hashes at once;
//! - [`session`]: the browser sessions and the login limiter, in memory;
//! - [`login`] and [`login_routes`]: the operator's sign-in: `POST /v1/login`, `POST /v1/logout`,
//!   `GET /v1/session` and `POST /v1/password` on the private surface, and the session cookie
//!   the JSON gateway accepts beside a bearer token;
//! - [`tokens`]: the operator's named tokens, kept as hashes and re-read while the coordinator
//!   runs;
//! - [`service`]: the coordinator itself: heartbeats in, the desired state set by CI's OIDC
//!   token or an operator token, the status read by the operator token;
//! - `releases`: the release each version was set with by `SetDesired` with targets, kept
//!   beside the desired state, checked by the rules of `hostkeeper-release`, and read back by
//!   `Releases.GetRelease`;
//! - `repositories`: the registry of package repositories the operator keeps (`Repositories`:
//!   [`operator_repositories`]), kept beside the desired state, and `repository_push`: the
//!   set of it each Linux host is sent in the answer to a heartbeat over gRPC, and what its
//!   daemon reported of it;
//! - [`operator_keys`]: the operator's SSH public keys of each host group, read from
//!   `--operator-keys-file` and re-read while the coordinator runs, the set each host is sent in
//!   the answer to a heartbeat over gRPC, and what its daemon reported of it;
//! - [`prerequisites`]: the host prerequisites of each host group (Apple's Command Line Tools on a
//!   Mac, the distribution's packages on Linux), read from `--host-prerequisites-file` and re-read while the coordinator runs, the set
//!   each host is sent in the answer to a heartbeat over gRPC, and what its daemon reported of
//!   them;
//! - `console`: the operator's `Console` calls (a Linux server's power and boot device through its
//!   BMC, and the console sessions) and the WebSocket that attaches to a session (a Linux server's
//!   Serial over LAN, a Mac's Screen Sharing), over `hostkeeper_console`, with the three files of
//!   the `--console-*` flags re-read while the coordinator runs and the `ipmitool` process;
//! - [`status`]: what an operator reads, and the convergence of a service;
//! - [`alerts`]: the conditions that need a person, derived from what the coordinator holds,
//!   answered by `Alerts.List` and logged with an `alert=` field;
//! - [`hardware_log`]: each host's hardware event log, kept in the database's table
//!   `hardware_events` or in a file beside the state file (`hardware_files`), written once per
//!   record and never changed, and answered by `Hardware.Log`; `log_records`, the records the
//!   coordinator writes to it itself (an alert's raising and clearing, a short capacity, an
//!   operator's note);
//! - `baseline` and `baseline_files`: each host's capacity baseline, seeded from its inventory
//!   record's installed memory, judged at every heartbeat that reports the host's capacity, kept in
//!   the database's table `host_baselines` or in a file beside the state file; `alerts_notes`,
//!   `Alerts.Acknowledge` and `Alerts.Rebaseline`, each with an operator's notes;
//! - `service_health` and `service_health_files`: what each host's gRPC heartbeats say of its
//!   managed services, kept as its last word, and when each became unhealthy, kept in the
//!   database's table `service_unhealthy` or in a file beside the state file, which the alerts
//!   `service_unhealthy` and `service_crash_loop` read;
//! - [`stamp`]: the commit and the version `--version` prints;
//! - [`http`] and [`listen`]: the two HTTP surfaces (the heartbeat surface and the private
//!   surface of CI and the operator) and the TLS listeners under them; `health`, the plain
//!   loopback listener of `--health-listen` that answers `GET /healthz` to a probe;
//!   `version_route`, the private surface's `GET /v1/version`, which says which release the
//!   coordinator is;
//! - [`grpc`]: the gRPC services on those surfaces (`hostkeeper.agent.v1.Coordinator` on the
//!   heartbeat one, `hostkeeper.operator.v1` on the private one), the JSON gateway of the
//!   operator API, and the router that tells them from the frozen JSON routes;
//! - `wait`: `Releases.WaitConverged`, a read of the convergence held until it ends the wait,
//!   and the call deadline and connection rule a held call has;
//! - [`ui`]: the static files of `--ui-dir` (by default, for the binary,
//!   [`config::DEFAULT_UI_DIR`] when it is a directory), which the private surface serves under
//!   `/ui/`;
//! - [`config`]: the flags and the start, under the [`lock`] of the state files, with CI's spent
//!   token ids in the [`jti_file`] beside them.
//! - [`backup`]: `backup` and `restore`, a copy of the state files and the enrollment store
//!   taken under the same lock, with the SHA-256 of each file in its manifest, and putting one
//!   back into targets that hold no state;
//! - [`transfer`]: `export`, the state of the database of `--database-dsn-file` written into
//!   files of the file store that hold no state.
//!
//! The wire types of the heartbeat and the reply are `hostkeeper_wire::wire`.

/// The commit this coordinator was built from: the 12 digits `--version` shows after the
/// `+` (from a release build's `RELEASE_COMMIT`, else from the checkout), or `unknown` where
/// the build had neither (see [`stamp`]). `GET /v1/status` and `GET /v1/convergence` say it as
/// `commit`.
pub const BUILD_COMMIT: &str = stamp::BUILD_COMMIT;

pub mod accounts;
pub mod acks;
pub(crate) mod agent_service;
pub mod alerts;
pub(crate) mod alerts_notes;
pub mod assign;
pub mod assignment;
pub mod audit_actions;
pub(crate) mod audit_file;
pub(crate) mod auto_force;
pub mod backup;
pub mod bake;
pub(crate) mod baseline;
pub(crate) mod baseline_files;
mod bmc_report;
pub mod ca_check;
pub mod canary;
pub mod clear_record;
pub mod config;
pub mod config_job_server;
pub mod config_maintenance;
pub mod config_xcode;
pub(crate) mod console;
pub mod converge;
pub mod decide;
pub(crate) mod decide_maintenance;
pub mod defer;
pub mod desired;
pub mod enrollment;
pub(crate) mod facts;
pub(crate) mod failed_hosts;
mod features;
pub mod fleet;
pub mod force;
pub(crate) mod force_rollback;
pub(crate) mod full_disk_access;
pub(crate) mod graceful;
pub(crate) mod group_converge;
mod group_halt;
pub(crate) mod group_reach;
pub(crate) mod group_scope;
pub(crate) mod group_uninstall;
pub mod grpc;
pub mod halt;
pub(crate) mod halt_heal;
pub(crate) mod hardware_files;
pub mod hardware_log;
pub(crate) mod health;
pub mod holds;
pub(crate) mod host_group_proto;
pub(crate) mod host_groups;
pub mod host_health;
pub mod host_move;
pub mod hosts;
pub mod http;
pub mod identity;
pub mod initial_admin;
pub(crate) mod install_order;
pub(crate) mod intents;
pub mod inventory;
pub(crate) mod job_server;
pub(crate) mod jobs;
pub mod jti_file;
pub mod layout;
pub mod listen;
mod live;
pub mod lock;
pub(crate) mod log_records;
pub mod login;
pub(crate) mod login_routes;
pub(crate) mod macos_resolve;
pub mod maintenance;
#[cfg_attr(
    not(test),
    expect(
        dead_code,
        reason = "the maintenance runs read it; until they are built only its tests call it"
    )
)]
pub(crate) mod maintenance_effective;
pub(crate) mod maintenance_mac;
pub(crate) mod maintenance_operator;
pub(crate) mod maintenance_policy;
pub(crate) mod maintenance_runs;
pub(crate) mod maintenance_service;
pub(crate) mod maintenance_xcode;
pub mod membership;
pub(crate) mod moving;
pub mod operate;
pub mod operator;
pub mod operator_accounts;
pub mod operator_enrollment;
pub mod operator_host_groups;
pub mod operator_keys;
pub mod operator_layout;
pub mod operator_repositories;
pub mod ops;
pub(crate) mod ops_file;
pub mod order_terms;
mod orderable;
pub mod orders;
pub mod origin_https;
pub mod password;
pub(crate) mod picks;
pub(crate) mod placements;
mod plan_memo;
pub mod prerequisites;
pub mod proxy_protocol;
mod queue;
pub(crate) mod readiness_restart;
pub mod reconcile;
pub mod registry;
pub(crate) mod releases;
pub(crate) mod remote_login_probe;
pub(crate) mod repositories;
pub(crate) mod repository_credential;
pub(crate) mod repository_discover;
pub mod repository_origin;
pub(crate) mod repository_push;
pub(crate) mod repository_serve;
pub mod retry;
pub mod rollouts;
mod running;
pub(crate) mod self_heal;
pub(crate) mod serial_console_report;
pub mod service;
mod service_errors;
pub(crate) mod service_health;
pub(crate) mod service_health_files;
pub(crate) mod service_put;
pub(crate) mod service_repository;
pub mod services;
pub mod session;
pub(crate) mod silent;
pub(crate) mod ssh_access;
pub(crate) mod ssh_book;
pub mod ssh_ca;
pub(crate) mod ssh_cert;
pub(crate) mod ssh_client;
pub mod ssh_heartbeat;
#[cfg(test)]
mod ssh_host_tests;
pub(crate) mod ssh_ledger;
pub mod ssh_operators;
pub mod ssh_sign;
pub(crate) mod ssh_terminal;
pub(crate) mod ssh_terminal_route;
pub(crate) mod ssh_tunnel;
pub mod stages;
pub mod stamp;
pub mod status;
pub(crate) mod store;
pub mod tokens;
pub mod transfer;
pub mod trusted_publishers;
pub mod trusted_root;
pub mod ui;
pub mod verdict_file;
pub mod verdicts;
pub(crate) mod version_route;
pub(crate) mod wait;
pub(crate) mod websocket;
pub(crate) mod write_record;
pub(crate) mod xcode_feed;
pub(crate) mod xcode_files;
pub(crate) mod xcode_get;
pub(crate) mod xcode_put;
pub(crate) mod xcode_service;
pub(crate) mod xcode_store;

#[cfg(test)]
mod agent_service_tests;
#[cfg(test)]
mod assign_calls_tests;
#[cfg(test)]
mod assign_edge_tests;
#[cfg(test)]
mod assign_support;
#[cfg(test)]
mod assigned_counts_tests;
#[cfg(test)]
mod assignment_tests;
#[cfg(test)]
mod audit_actions_tests;
#[cfg(test)]
mod audit_file_tests;
#[cfg(test)]
mod audit_list_tests;
#[cfg(test)]
mod audit_only_tests;
#[cfg(test)]
mod audit_refusal_tests;
#[cfg(test)]
mod audit_rotation_tests;
#[cfg(test)]
pub(crate) mod backup_accounts_tests;
#[cfg(test)]
mod backup_baseline_tests;
#[cfg(test)]
mod backup_hardware_tests;
#[cfg(test)]
pub(crate) mod backup_layout_tests;
#[cfg(test)]
mod backup_refusal_tests;
#[cfg(test)]
mod backup_releases_tests;
#[cfg(test)]
pub(crate) mod backup_repositories_tests;
#[cfg(test)]
mod backup_segment_tests;
#[cfg(test)]
mod backup_tests;
#[cfg(test)]
mod backup_unhealthy_tests;
#[cfg(test)]
mod bake_canary_tests;
#[cfg(test)]
mod bake_review_tests;
#[cfg(test)]
pub(crate) mod baseline_store_tests;
#[cfg(test)]
#[cfg(test)]
mod by_groups_only_tests;
#[cfg(test)]
#[cfg(test)]
#[cfg(test)]
#[cfg(test)]
mod clear_record_tests;
#[cfg(test)]
mod clear_record_verdict_tests;
#[cfg(test)]
mod converge_repair_tests;
#[cfg(test)]
mod converge_tests;
#[cfg(test)]
mod decide_golden_tests;
#[cfg(test)]
mod decide_tests;
#[cfg(test)]
mod decide_why_tests;
#[cfg(test)]
mod defer_tests;
#[cfg(test)]
mod desired_dropped_tests;
#[cfg(test)]
mod desired_sync_tests;
#[cfg(test)]
mod desired_tests;
#[cfg(test)]
mod extras_dropped_tests;
#[cfg(test)]
mod facts_tests;
#[cfg(test)]
mod failed_hosts_tests;
#[cfg(test)]
mod failure_alerts_tests;
#[cfg(test)]
mod first_heartbeat_tests;
#[cfg(test)]
mod first_serving_tests;
#[cfg(test)]
mod fleet_retry_tests;
#[cfg(test)]
mod force_rollback_tests;
#[cfg(test)]
mod force_targets_tests;
#[cfg(test)]
mod force_tests;
#[cfg(test)]
mod group_calls_tests;
#[cfg(test)]
mod group_ci_tests;
#[cfg(test)]
mod group_converge_tests;
#[cfg(test)]
mod group_decision_support;
#[cfg(test)]
mod group_decision_tests;
#[cfg(test)]
mod group_first_install_tests;
#[cfg(test)]
mod group_force_tests;
#[cfg(test)]
mod group_halt_scope_tests;
#[cfg(test)]
mod group_incident_tests;
#[cfg(test)]
mod group_install_order_tests;
#[cfg(test)]
mod group_local_halt_tests;
#[cfg(test)]
mod group_marks_tests;
#[cfg(test)]
mod group_retry_tests;
#[cfg(test)]
mod group_set_desired_tests;
#[cfg(test)]
mod group_uninstall_tests;
#[cfg(test)]
mod halt_absent_tests;
#[cfg(test)]
mod halt_heal_force_tests;
#[cfg(test)]
mod halt_heal_served_tests;
#[cfg(test)]
mod halt_heal_tests;
#[cfg(test)]
mod halt_membership_tests;
#[cfg(test)]
mod halt_race_tests;
#[cfg(test)]
mod holds_calls_tests;
#[cfg(test)]
mod holds_tests;
#[cfg(test)]
mod host_cert_state_tests;
#[cfg(test)]
mod host_group_list_tests;
#[cfg(test)]
mod host_group_move_tests;
#[cfg(test)]
mod host_group_proto_tests;
#[cfg(test)]
mod host_group_put_maintenance_tests;
#[cfg(test)]
mod host_group_put_policy_tests;
#[cfg(test)]
mod host_group_put_tests;
#[cfg(test)]
mod host_group_remove_tests;
#[cfg(test)]
mod host_groups_access_tests;
#[cfg(test)]
mod host_groups_support;
#[cfg(test)]
mod host_held_tests;
#[cfg(test)]
mod host_inventory_tests;
#[cfg(test)]
mod hosts_groups_tests;
#[cfg(test)]
mod hosts_tests;
#[cfg(test)]
mod http_tests;
#[cfg(test)]
mod index_set_support;
#[cfg(test)]
mod index_set_tests;
#[cfg(test)]
mod install_tests;
#[cfg(test)]
mod inventory_platform_tests;
#[cfg(test)]
mod inventory_tests;
#[cfg(test)]
mod inventory_update_tests;
#[cfg(test)]
mod inventory_window_tests;
#[cfg(test)]
mod live_converged_tests;
#[cfg(test)]
mod live_tests;
#[cfg(test)]
pub(crate) mod login_support;
#[cfg(test)]
mod macos_resolve_tests;
#[cfg(test)]
mod maintenance_calls_tests;
#[cfg(test)]
mod marks_support;
#[cfg(test)]
mod marks_tests;
#[cfg(test)]
mod membership_tests;
#[cfg(test)]
mod moving_facts_tests;
#[cfg(test)]
mod moving_tests;
#[cfg(test)]
mod no_all_group_tests;
#[cfg(test)]
mod one_live_update_coordinator_tests;
#[cfg(test)]
mod one_live_update_release_tests;
#[cfg(test)]
mod one_live_update_restart_tests;
#[cfg(test)]
mod one_live_update_tests;
#[cfg(test)]
mod operator_layout_sled_tests;
#[cfg(test)]
mod operator_layout_tests;
#[cfg(test)]
mod operator_repositories_tests;
#[cfg(test)]
mod ops_commit_tests;
#[cfg(test)]
mod ops_crash_tests;
#[cfg(test)]
mod ops_downgrade_tests;
#[cfg(test)]
mod ops_platform_tests;
#[cfg(test)]
mod ops_tests;
#[cfg(test)]
mod order_terms_tests;
#[cfg(test)]
mod origin_https_tests;
#[cfg(test)]
mod password_tests;
#[cfg(test)]
mod picks_private_tests;
#[cfg(test)]
mod picks_tests;
#[cfg(test)]
mod plan_rollout_tests;
#[cfg(test)]
mod plan_status_tests;
#[cfg(test)]
mod priority_tests;
#[cfg(test)]
mod queue_stuck_tests;
#[cfg(test)]
mod queue_tests;
#[cfg(test)]
mod readiness_restart_tests;
#[cfg(test)]
mod readiness_restart_verdict_tests;
#[cfg(test)]
mod recorded_definition_tests;
#[cfg(test)]
mod recorded_review_tests;
#[cfg(test)]
#[cfg(test)]
#[cfg(test)]
#[cfg(test)]
mod release_set_repository_tests;
#[cfg(test)]
mod release_set_tests;
#[cfg(test)]
mod releases_tests;
#[cfg(test)]
mod repositories_support;
#[cfg(test)]
mod repositories_tests;
#[cfg(test)]
mod repository_discover_tests;
#[cfg(test)]
mod repository_listen_tests;
#[cfg(test)]
mod repository_origin_support;
#[cfg(test)]
mod repository_origin_tests;
#[cfg(test)]
mod repository_private_tests;
#[cfg(test)]
mod repository_push_group_tests;
#[cfg(test)]
mod repository_push_private_tests;
#[cfg(test)]
mod repository_push_tests;
#[cfg(test)]
mod retry_tests;
#[cfg(test)]
mod rollback_definition_tests;
#[cfg(test)]
mod rollback_membership_tests;
#[cfg(test)]
mod rollback_override_tests;
#[cfg(test)]
mod rollback_race_tests;
#[cfg(test)]
mod rollback_tests;
#[cfg(test)]
mod rollouts_calls_support;
#[cfg(test)]
mod rollouts_calls_tests;
#[cfg(test)]
mod rollouts_refusal_tests;
#[cfg(test)]
mod rollouts_restart_tests;
#[cfg(test)]
mod rollouts_state_tests;
#[cfg(test)]
mod running_tests;
#[cfg(test)]
mod self_update_fallback_tests;
#[cfg(test)]
mod service_put_tests;
#[cfg(test)]
mod service_repository_tests;
#[cfg(test)]
mod service_tests;
#[cfg(test)]
mod services_repository_tests;
#[cfg(test)]
mod services_tests;
#[cfg(test)]
mod session_tests;
#[cfg(test)]
mod silent_health_tests;
#[cfg(test)]
mod silent_tests;
#[cfg(test)]
mod stages_edge_tests;
#[cfg(test)]
mod stages_tests;
#[cfg(test)]
mod state_safety_digest_tests;
#[cfg(test)]
mod state_safety_halt_tests;
#[cfg(test)]
mod state_safety_jti_tests;
#[cfg(test)]
mod state_safety_rollout_tests;
#[cfg(test)]
mod status_service_tests;
#[cfg(test)]
mod store_orders_tests;
#[cfg(test)]
mod stuck_order_tests;
#[cfg(test)]
mod stuck_rollouts_tests;
#[cfg(test)]
mod testutil;
#[cfg(test)]
mod tierstore_service_tests;
#[cfg(test)]
mod tokens_tests;
#[cfg(test)]
mod try_per_service_tests;
#[cfg(test)]
mod try_refusal_tests;
#[cfg(test)]
mod uninstall_tests;
#[cfg(test)]
mod unmark_tests;
#[cfg(test)]
mod verdict_acks_tests;
#[cfg(test)]
mod verdict_file_tests;
#[cfg(test)]
mod version_route_tests;
#[cfg(test)]
mod xcode_job_tests;
