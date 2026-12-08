use std::collections::BTreeSet;

use hostkeeper_proto::hostkeeper::operator::v1 as proto;

use super::Kind;

/// Every kind, in the order `Alerts.List` answers them.
const ALL: &[Kind] = &[
    Kind::Halt,
    Kind::WaitingForOperator,
    Kind::Duplicate,
    Kind::DuplicateClaimPending,
    Kind::FailedCanary,
    Kind::HeldOnBadVersion,
    Kind::AbandonedWhileUpdating,
    Kind::SilentHost,
    Kind::CertNearExpiry,
    Kind::StoreUnreachable,
    Kind::TrustedRoot,
    Kind::PrerequisiteFailed,
    Kind::XcodeReleaseWaiting,
    Kind::XcodeVersionTaken,
    Kind::UpdatesDue,
    Kind::FailedUpdate,
    Kind::HostHalt,
    Kind::MaintenanceHalted,
    Kind::MaintenanceNotBack,
    Kind::RepeatedDeferral,
    Kind::HardwareFault,
    Kind::CapacityRegressed,
    Kind::StorageFailing,
    Kind::UnexpectedReboot,
    Kind::ServiceUnhealthy,
    Kind::ServiceCrashLoop,
    Kind::HostNotMonitored,
    Kind::BmcMissing,
    Kind::SilentWhileUpdating,
    Kind::HostRefusesJobs,
];

/// Where `kind` is in [`ALL`]. The match has no wildcard, so a kind added to [`Kind`] does not
/// build until it is listed here, and so in [`ALL`] and in the table below.
const fn listed(kind: Kind) -> usize {
    match kind {
        Kind::Halt => 0,
        Kind::WaitingForOperator => 1,
        Kind::Duplicate => 2,
        Kind::DuplicateClaimPending => 3,
        Kind::FailedCanary => 4,
        Kind::HeldOnBadVersion => 5,
        Kind::AbandonedWhileUpdating => 6,
        Kind::SilentHost => 7,
        Kind::CertNearExpiry => 8,
        Kind::StoreUnreachable => 9,
        Kind::TrustedRoot => 10,
        Kind::PrerequisiteFailed => 11,
        Kind::XcodeReleaseWaiting => 12,
        Kind::XcodeVersionTaken => 13,
        Kind::UpdatesDue => 14,
        Kind::FailedUpdate => 15,
        Kind::HostHalt => 16,
        Kind::MaintenanceHalted => 17,
        Kind::MaintenanceNotBack => 18,
        Kind::RepeatedDeferral => 19,
        Kind::HardwareFault => 20,
        Kind::CapacityRegressed => 21,
        Kind::StorageFailing => 22,
        Kind::UnexpectedReboot => 23,
        Kind::ServiceUnhealthy => 24,
        Kind::ServiceCrashLoop => 25,
        Kind::HostNotMonitored => 26,
        Kind::BmcMissing => 27,
        Kind::SilentWhileUpdating => 28,
        Kind::HostRefusesJobs => 29,
    }
}

/// Proves: the kinds of host health (the hardware kinds, `host_not_monitored` and the two service
/// kinds) and `host_refuses_jobs` are not noted in the rows of `alerts` and every kind before them
/// is.
///
/// Catches: a host-health kind noted in the rows, whose key holds no finding, `host_refuses_jobs`
/// noted there, whose row a coordinator that has not yet read the job server would delete, and a
/// kind from before host health left out of the rows, which the coordinators of one database no
/// longer log once.
#[test]
fn only_the_kinds_before_host_health_are_noted_in_the_rows() {
    let health = [
        Kind::HardwareFault,
        Kind::CapacityRegressed,
        Kind::StorageFailing,
        Kind::UnexpectedReboot,
        Kind::ServiceUnhealthy,
        Kind::ServiceCrashLoop,
        Kind::HostNotMonitored,
        Kind::BmcMissing,
        Kind::HostRefusesJobs,
    ];
    for &kind in ALL {
        assert_eq!(kind.noted_in_rows(), !health.contains(&kind), "{kind:?}");
    }
    assert_eq!(
        ALL.iter().filter(|kind| kind.noted_in_rows()).count(),
        ALL.len() - health.len()
    );
}

/// Proves: `silent_host` and `service_crash_loop` are critical (a host that stopped heartbeating,
/// or a service restarting over and over, is a risk now), and the kinds derived from a host's
/// hardware, and `service_unhealthy`, are warnings by default: their alerts carry a severity of
/// their own.
///
/// Catches: `silent_host` left at warning, and a hardware kind that answers critical for every
/// record whatever the record's severity.
#[test]
fn a_silent_host_is_critical_and_the_hardware_kinds_default_to_warning() {
    assert_eq!(Kind::SilentHost.severity(), proto::AlertSeverity::Critical);
    for kind in [
        Kind::HardwareFault,
        Kind::StorageFailing,
        Kind::CapacityRegressed,
        Kind::UnexpectedReboot,
        Kind::ServiceUnhealthy,
        Kind::HostNotMonitored,
        Kind::BmcMissing,
    ] {
        assert_eq!(kind.severity(), proto::AlertSeverity::Warning, "{kind:?}");
    }
    assert_eq!(
        Kind::ServiceCrashLoop.severity(),
        proto::AlertSeverity::Critical
    );
}

/// Catches a kind whose log token, severity or wire value changed, and one left out of the list:
/// every kind, in the order `Alerts.List` answers them, has exactly its `alert=` token, its
/// severity and its `operator.proto` value, by number and by name.
#[test]
fn every_kind_keeps_its_token_severity_and_wire_value() {
    use proto::AlertSeverity::{Critical, Warning};
    let table: Vec<_> = ALL
        .iter()
        .map(|&kind| {
            let wire = kind.proto();
            (
                kind.log_token(),
                kind.severity(),
                wire as i32,
                wire.as_str_name(),
            )
        })
        .collect();
    assert_eq!(
        table,
        [
            ("halt", Critical, 1, "ALERT_KIND_HALT"),
            (
                "waiting_for_operator",
                Warning,
                2,
                "ALERT_KIND_WAITING_FOR_OPERATOR"
            ),
            ("duplicate", Critical, 3, "ALERT_KIND_DUPLICATE"),
            (
                "duplicate_claim",
                Warning,
                4,
                "ALERT_KIND_DUPLICATE_CLAIM_PENDING"
            ),
            ("canary_failed", Critical, 5, "ALERT_KIND_FAILED_CANARY"),
            (
                "held_on_bad_version",
                Warning,
                6,
                "ALERT_KIND_HELD_ON_BAD_VERSION"
            ),
            (
                "exclude_abandon",
                Warning,
                7,
                "ALERT_KIND_ABANDONED_WHILE_UPDATING"
            ),
            ("silent_host", Critical, 8, "ALERT_KIND_SILENT_HOST"),
            (
                "cert_near_expiry",
                Warning,
                9,
                "ALERT_KIND_CERT_NEAR_EXPIRY"
            ),
            (
                "store_unreachable",
                Critical,
                10,
                "ALERT_KIND_STORE_UNREACHABLE"
            ),
            ("trusted_root", Warning, 11, "ALERT_KIND_TRUSTED_ROOT"),
            (
                "prerequisite_failed",
                Warning,
                16,
                "ALERT_KIND_PREREQUISITE_FAILED"
            ),
            (
                "xcode_release_waiting",
                Warning,
                17,
                "ALERT_KIND_XCODE_RELEASE_WAITING"
            ),
            (
                "xcode_version_taken",
                Warning,
                18,
                "ALERT_KIND_XCODE_VERSION_TAKEN"
            ),
            ("updates_due", Warning, 19, "ALERT_KIND_UPDATES_DUE"),
            ("failed_update", Critical, 20, "ALERT_KIND_FAILED_UPDATE"),
            ("host_halt", Critical, 21, "ALERT_KIND_HOST_HALT"),
            (
                "maintenance_halted",
                Critical,
                22,
                "ALERT_KIND_MAINTENANCE_HALTED"
            ),
            (
                "maintenance_not_back",
                Critical,
                23,
                "ALERT_KIND_MAINTENANCE_NOT_BACK"
            ),
            (
                "repeated_deferral",
                Critical,
                24,
                "ALERT_KIND_REPEATED_DEFERRAL"
            ),
            ("hardware_fault", Warning, 25, "ALERT_KIND_HARDWARE_FAULT"),
            (
                "capacity_regressed",
                Warning,
                26,
                "ALERT_KIND_CAPACITY_REGRESSED"
            ),
            ("storage_failing", Warning, 27, "ALERT_KIND_STORAGE_FAILING"),
            (
                "unexpected_reboot",
                Warning,
                28,
                "ALERT_KIND_UNEXPECTED_REBOOT"
            ),
            (
                "service_unhealthy",
                Warning,
                29,
                "ALERT_KIND_SERVICE_UNHEALTHY"
            ),
            (
                "service_crash_loop",
                Critical,
                30,
                "ALERT_KIND_SERVICE_CRASH_LOOP"
            ),
            (
                "host_not_monitored",
                Warning,
                31,
                "ALERT_KIND_HOST_NOT_MONITORED"
            ),
            ("bmc_missing", Warning, 32, "ALERT_KIND_BMC_MISSING"),
            (
                "silent_while_updating",
                Critical,
                33,
                "ALERT_KIND_SILENT_WHILE_UPDATING"
            ),
            (
                "host_refuses_jobs",
                Warning,
                34,
                "ALERT_KIND_HOST_REFUSES_JOBS"
            ),
        ]
    );
}

/// Catches a kind missing from the list or listed twice, the list out of the order `Alerts.List`
/// answers in (the order of [`Kind`]), and two kinds sharing a log token or a wire value: each
/// kind is at its own place in the list, the list is strictly ascending, and the tokens and the
/// wire values are distinct, one per kind, none of them `ALERT_KIND_UNSPECIFIED`.
#[test]
fn the_list_holds_every_kind_once_in_answer_order_with_distinct_tokens_and_values() {
    for (place, &kind) in ALL.iter().enumerate() {
        assert_eq!(listed(kind), place, "{kind:?}");
    }
    assert!(ALL.windows(2).all(|pair| pair[0] < pair[1]));
    let tokens: BTreeSet<&str> = ALL.iter().copied().map(Kind::log_token).collect();
    assert_eq!(tokens.len(), ALL.len());
    let values: BTreeSet<i32> = ALL.iter().map(|kind| kind.proto() as i32).collect();
    assert_eq!(values.len(), ALL.len());
    assert!(!values.contains(&(proto::AlertKind::Unspecified as i32)));
}
