# =============================================================================
# consts.mojo -- the spans of time, the feature names and the limits the decision reads.
# =============================================================================
#
# The constants of crates/hostkeeper-coordinator/src: fleet.rs (`DOWN_AFTER`, `QUIET_START`,
# `ORDER_AGE`), silent.rs (`SILENT_UPDATE_AFTER`), membership.rs
# (`HEARTBEAT_V2`), orders.rs (`INSTALL_FEATURE`), force_rollback.rs (`FEATURE`,
# `BELOW_RUNNING`), picks.rs (`TARGET_FEATURE`), repository_push.rs (`PRIVATE_FEATURE`),
# services.rs (`DEFAULT_REPOSITORY`), desired.rs (`FORMAT_ROLES`, `MAX_COUNT`), bake.rs
# (`MAX_BAKE_BEATS`), defer.rs and stages.rs, with hostkeeper-release's `ARCHIVE_INSTALLER`.
#
# Every span of time is a whole number of seconds (the Rust code builds each from
# `Duration::from_secs`), so a time or a span is an `Int` count of seconds, and the
# saturating subtraction of a `Duration` is `sat_sub`. The saturating sums and products stop at
# `Int.max` (2^63 - 1) where the Rust code stops at `u64::MAX`; the two differ only for a span
# of more than 292 billion years, which a TOML integer cannot name (it is a signed 64-bit number)
# and a host's `retry_after_secs` can (`defer.mojo` clamps it to `Int.max`).
# =============================================================================

comptime DOWN_AFTER: Int = 45
"""How long a host may be silent before it is not live (fleet.rs `DOWN_AFTER`)."""
comptime QUIET_START: Int = 30
"""The default quiet start: no order is given for this long after the coordinator starts (fleet.rs `QUIET_START`)."""
comptime ORDER_AGE: Int = 120
"""How long an order holds its slot while its host still heartbeats (fleet.rs `ORDER_AGE`)."""
comptime SILENT_UPDATE_AFTER: Int = 3600
"""How long a host may be silent while its last word is an update before that word holds nothing (silent.rs)."""

comptime HEARTBEAT_V2: StaticString = "heartbeat-v2"
"""The feature of an agent that lists every service it runs, the legacy service included (membership.rs)."""
comptime INSTALL_FEATURE: StaticString = "install-v1"
"""The feature of an agent that takes an install (orders.rs)."""
comptime FORCE_ROLLBACK_FEATURE: StaticString = "force-rollback-v1"
"""The feature of a daemon that takes the `force_rollback` verb (force_rollback.rs `FEATURE`)."""
comptime TARGET_FEATURE: StaticString = "target-v1"
"""The feature of a daemon that lists its installers (picks.rs)."""
comptime PRIVATE_FEATURE: StaticString = "private-repository-v1"
"""The feature of a daemon that reads a private repository (repository_push.rs)."""
comptime ARCHIVE_INSTALLER: StaticString = "hostkeeper-archive"
"""The installer of a service that runs from archives (hostkeeper-release's `ARCHIVE_INSTALLER`)."""
comptime COORDINATOR_STORE: StaticString = "coordinator"
"""The store of a location that only the coordinator reads (picks.rs `COORDINATOR_STORE`)."""
comptime BELOW_RUNNING: StaticString = "below_running"
"""The reason a daemon refuses an `update` below the version it runs with (force_rollback.rs)."""

comptime DEFAULT_REPOSITORY: StaticString = "komira"
"""The repository a service names when its table has no `repository` (services.rs)."""
comptime MAX_COUNT: Int = 10_000
"""The most a count of the rollout file or of the desired state may be (desired.rs `MAX_COUNT`)."""
comptime MAX_BAKE_BEATS: Int = 100
"""The most beats a definition may ask a host to bake for (bake.rs)."""
comptime MAX_STAGES: Int = 16
"""The most stages a plan may have (stages.rs)."""
comptime MAX_FACTOR: Int = 16
"""The largest factor a definition's `defer_backoff` may set (defer.rs)."""
comptime MAX_BACKOFF_SECS: Int = 7 * 24 * 3600
"""The longest cap a definition's `defer_backoff` may set: a week (defer.rs)."""
comptime MAX_LABELS: Int = 8
"""The most labels a selector may name (ops.rs)."""
comptime MAX_LABEL_BYTES: Int = 32
"""The longest label key or value, in bytes (ops.rs)."""
comptime MAX_REPOSITORY_BYTES: Int = 32
"""The longest repository name, in bytes (hostkeeper-release's grammar)."""
comptime REPEATED_DEFERRALS: Int = 3
"""How many episodes in a row of one version, each for the same reason, make a deferral an alert (defer.rs)."""
comptime INSTALLER_NOT_LISTED: StaticString = "installer_not_listed"
"""The reason of a deferral that opens no wait (defer.rs)."""


def FORMAT_ROLES() -> List[String]:
    """The desired-state format's four roles, in their order (desired.rs `FORMAT_ROLES`)."""
    var roles = List[String]()
    roles.append("frontend")
    roles.append("storage")
    roles.append("daemon")
    roles.append("mac-daemon")
    return roles^


def DEFAULT_STAGES() -> List[Int]:
    """The plan of a service that names none: 1, 10, 50 and 100 percent, each entered by itself (stages.rs)."""
    var stages = List[Int]()
    stages.append(1)
    stages.append(10)
    stages.append(50)
    stages.append(100)
    return stages^


def CLEARS_BY_ITSELF() -> List[String]:
    """The reasons of a failure the host can clear by itself (failed_hosts.rs `CLEARS_BY_ITSELF`)."""
    var reasons = List[String]()
    reasons.append("busy")
    reasons.append("verify_unavailable")
    reasons.append("fetch_failed")
    reasons.append("package_manager_busy")
    reasons.append("no_space")
    return reasons^


def sat_sub(a: Int, b: Int) -> Int:
    """`a - b`, at least 0: `Duration::saturating_sub` over whole seconds."""
    if a > b:
        return a - b
    return 0


def sat_add(a: Int, b: Int) -> Int:
    """`a + b`, at most `Int.max`: `Duration::saturating_add` over whole seconds."""
    if b > 0 and a > Int.max - b:
        return Int.max
    return a + b


def sat_mul(a: Int, b: Int) -> Int:
    """`a * b` of two non-negative numbers, at most `Int.max`: `u64::saturating_mul`."""
    if a == 0 or b == 0:
        return 0
    if a > Int.max // b:
        return Int.max
    return a * b


def sat_pow(base: Int, exp: Int) -> Int:
    """`base ** exp` of a non-negative base, at most `Int.max`: `u64::saturating_pow`."""
    if exp == 0:
        return 1
    if base <= 1:
        return base
    var out = 1
    for _ in range(exp):
        out = sat_mul(out, base)
        if out == Int.max or out == 0:
            break
    return out
