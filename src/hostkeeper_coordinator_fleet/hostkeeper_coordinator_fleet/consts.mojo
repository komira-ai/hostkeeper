# =============================================================================
# consts.mojo -- the names the coordinator's calls and its audit share.
# =============================================================================
#
# The names the Rust crate keeps beside the code that uses them, in one place so that the modules of this package, and
# the ports of the calls to come, read each from where they already are: the audit actors (reconcile.rs `COORDINATOR`
# and `CI`, tokens.rs `MDM_NONCE_ACTOR`, `MDM_GATE_ACTOR`, `LEGACY_NAME`, enrollment.rs `INVENTORY_APPROVER`), the audit
# action of a move (moving.rs), the most bytes of a reason (ops.rs), and the names of the features the coordinator
# advertises (each module's `FEATURE`: halt.rs, force.rs, grpc, repository_push.rs, facts.rs, operator_keys.rs,
# ssh_heartbeat.rs, prerequisites.rs, maintenance.rs, host_health.rs, clear_record.rs). The features that
# hostkeeper_decide or hostkeeper_wire name already (`heartbeat-v2`, `force-rollback-v1`, `order-v1`, `target-v1`,
# `verdict-acks-v1`) are theirs.
#
# Differences from the Rust: none, but the place of each name.
# =============================================================================

comptime COORDINATOR: StaticString = "coordinator"
"""The audit actor of the coordinator's own changes (reconcile.rs)."""
comptime CI: StaticString = "ci"
"""The audit actor of a change CI makes (reconcile.rs)."""
comptime MDM_NONCE_ACTOR: StaticString = "mdm-nonce"
"""The audit actor of a Mac approved by its MDM nonce, of an earlier release (tokens.rs)."""
comptime MDM_GATE_ACTOR: StaticString = "mdm-gate"
"""The audit actor of the MDM gate, of an earlier release (tokens.rs)."""
comptime INVENTORY_APPROVER: StaticString = "inventory"
"""The audit actor of an automatic approval (enrollment.rs)."""
comptime LEGACY_NAME: StaticString = "operator"
"""The name `--operator-token-file` gives its one token (tokens.rs)."""

comptime ACTION_MOVE: StaticString = "host_move"
"""The audit action of a host's move into a host group (moving.rs)."""
comptime MAX_REASON_BYTES: Int = 256
"""The most bytes of a reason (ops.rs)."""
comptime MAX_LABEL_BYTES: Int = 32
"""The most bytes of a token name or a label (ops.rs `label`)."""

comptime DEFERRED_FEATURE: StaticString = "deferred-v1"
"""A `deferred` report ends the order, holds no slot and backs the host off."""
comptime HALT_FEATURE: StaticString = "halt-v1"
"""The clear generations of a halt (halt.rs)."""
comptime FORCED_FEATURE: StaticString = "forced-v1"
"""The `force` order of a standing force (force.rs)."""
comptime GRPC_FEATURE: StaticString = "grpc-v1"
"""The agent API is served on the heartbeat listener."""
comptime REPOSITORIES_FEATURE: StaticString = "repositories-v1"
"""The report of a gRPC heartbeat is read and the host is sent its repositories (repository_push.rs)."""
comptime FACTS_FEATURE: StaticString = "facts-v1"
"""The facts generation of a gRPC heartbeat is read and the host is sent its facts (facts.rs)."""
comptime OPERATOR_KEYS_FEATURE: StaticString = "operator-keys-v1"
"""The operator keys of the host's group are sent (operator_keys.rs)."""
comptime SSH_FEATURE: StaticString = "ssh-v1"
"""The sshd access of the host is sent (ssh_heartbeat.rs)."""
comptime PREREQUISITES_FEATURE: StaticString = "prerequisites-v1"
"""The host prerequisites of the host's group are sent (prerequisites.rs)."""
comptime MAINTENANCE_FEATURE: StaticString = "maintenance-v1"
"""The maintenance report of a heartbeat is read and the `maintain` order sent (maintenance.rs)."""
comptime HOST_HEALTH_FEATURE: StaticString = "host-health-v1"
"""The health of a gRPC heartbeat is read and judged, and the records written are named (host_health.rs)."""
comptime CLEAR_RECORD_FEATURE: StaticString = "clear-record-v1"
"""The `clear_record` order (clear_record.rs)."""
