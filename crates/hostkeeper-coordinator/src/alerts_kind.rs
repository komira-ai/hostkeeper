//! The kinds of alert ([`Kind`]) and what each kind is outside its derivation: the `alert=` token
//! of its log line ([`Kind::log_token`]), its severity ([`Kind::severity`]) and its value in
//! `hostkeeper.operator.v1` ([`Kind::proto`]). The derivations are in [`crate::alerts`], one per
//! kind; [`crate::alerts::Kind`] is this type.

use hostkeeper_proto::hostkeeper::operator::v1 as proto;

/// What an alert is about, in the order `Alerts.List` answers them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Kind {
    /// A service is halted.
    Halt,
    /// A host waits for an operator to approve its enrollment.
    WaitingForOperator,
    /// Two live daemons report one host's identity.
    Duplicate,
    /// A pending request claims an identity another host or request has.
    DuplicateClaimPending,
    /// A canary failed a release.
    FailedCanary,
    /// A held host runs a version marked bad.
    HeldOnBadVersion,
    /// An operator abandoned a host that may be mid-update.
    AbandonedWhileUpdating,
    /// A host has not heartbeated for the silent-host threshold.
    SilentHost,
    /// The coordinator's certificate for its hosts expires soon.
    CertNearExpiry,
    /// The store's link to its database is lost.
    StoreUnreachable,
    /// A host's trusted root is stale, missing or unparseable.
    TrustedRoot,
    /// A host's daemon failed to make sure of a host prerequisite.
    PrerequisiteFailed,
    /// The list of Xcode releases has a release newer than any the Xcode store holds.
    XcodeReleaseWaiting,
    /// An upload of a second build under a version the Xcode store holds was refused.
    XcodeVersionTaken,
    /// Hosts of a host group have updates due.
    UpdatesDue,
    /// A host failed its update or install of a service's desired version.
    FailedUpdate,
    /// A host holds a halt of a service of its own.
    HostHalt,
    /// A host's turn of a maintenance run halted.
    MaintenanceHalted,
    /// A host rebooting in its turn of a maintenance run is silent past its group's
    /// `return_secs`.
    MaintenanceNotBack,
    /// A host declined a service's desired version several times in a row for one reason.
    RepeatedDeferral,
    /// A fault in the host's memory, CPU, PCIe, thermal, power or board the hardware event log
    /// holds ([`crate::alerts::log_alerts`]); its severity is the record's.
    HardwareFault,
    /// The host's capacity (memory, CPUs, disks or network interfaces) is short of its baseline:
    /// a `capacity_short` record asserted and not deasserted.
    CapacityRegressed,
    /// A disk of the host is failing, or a filesystem of it is nearly full; its severity is the
    /// record's.
    StorageFailing,
    /// The host rebooted with no clean shutdown, outside a maintenance turn.
    UnexpectedReboot,
    /// A managed service of a host has been unhealthy for `--alert-unhealthy-secs`, or of half or
    /// more of a host group's hosts (`alerts_services.rs`); its severity is the
    /// alert's own.
    ServiceUnhealthy,
    /// A managed service's units on a host restarted more than `--alert-restarts` times in 10
    /// minutes.
    ServiceCrashLoop,
    /// A source of hardware events the host is expected to have is unsupported or unreadable on
    /// it, so its faults are not seen ([`crate::alerts::health::host_not_monitored`]).
    HostNotMonitored,
    /// A Linux host's BMC is absent or does not answer.
    BmcMissing,
    /// A host whose last word of a service is an update running has been silent long enough that
    /// the word holds no update slot and no rollout place ([`crate::silent`]).
    SilentWhileUpdating,
    /// A host has taken no job over a window while the job server refused it the jobs that wait
    /// for it ([`crate::placements`]).
    HostRefusesJobs,
}

impl Kind {
    /// The `alert=` field of its log line. The four kinds the coordinator logged before
    /// `Alerts.List` keep the tokens they had (`canary_failed`, `exclude_abandon`,
    /// `duplicate_claim`, `halt`), so a log search keeps finding them.
    #[must_use]
    pub const fn log_token(self) -> &'static str {
        match self {
            Self::Halt => "halt",
            Self::WaitingForOperator => "waiting_for_operator",
            Self::Duplicate => "duplicate",
            Self::DuplicateClaimPending => "duplicate_claim",
            Self::FailedCanary => "canary_failed",
            Self::HeldOnBadVersion => "held_on_bad_version",
            Self::AbandonedWhileUpdating => "exclude_abandon",
            Self::SilentHost => "silent_host",
            Self::CertNearExpiry => "cert_near_expiry",
            Self::StoreUnreachable => "store_unreachable",
            Self::TrustedRoot => "trusted_root",
            Self::PrerequisiteFailed => "prerequisite_failed",
            Self::XcodeReleaseWaiting => "xcode_release_waiting",
            Self::XcodeVersionTaken => "xcode_version_taken",
            Self::UpdatesDue => "updates_due",
            Self::FailedUpdate => "failed_update",
            Self::HostHalt => "host_halt",
            Self::MaintenanceHalted => "maintenance_halted",
            Self::MaintenanceNotBack => "maintenance_not_back",
            Self::RepeatedDeferral => "repeated_deferral",
            Self::HardwareFault => "hardware_fault",
            Self::CapacityRegressed => "capacity_regressed",
            Self::StorageFailing => "storage_failing",
            Self::UnexpectedReboot => "unexpected_reboot",
            Self::ServiceUnhealthy => "service_unhealthy",
            Self::ServiceCrashLoop => "service_crash_loop",
            Self::HostNotMonitored => "host_not_monitored",
            Self::BmcMissing => "bmc_missing",
            Self::SilentWhileUpdating => "silent_while_updating",
            Self::HostRefusesJobs => "host_refuses_jobs",
        }
    }

    /// How soon it needs a person: a stop, or a risk now, is critical. `hardware_fault`,
    /// `storage_failing` and `service_unhealthy` are warnings here: each alert of the first two
    /// carries the severity of its own records, and of the third its own, critical after 30
    /// minutes ([`crate::alerts::Said::severity`]).
    #[must_use]
    pub const fn severity(self) -> proto::AlertSeverity {
        match self {
            Self::Halt
            | Self::Duplicate
            | Self::FailedCanary
            | Self::StoreUnreachable
            | Self::FailedUpdate
            | Self::HostHalt
            | Self::MaintenanceHalted
            | Self::MaintenanceNotBack
            | Self::RepeatedDeferral
            | Self::SilentHost
            | Self::ServiceCrashLoop
            | Self::SilentWhileUpdating => proto::AlertSeverity::Critical,
            Self::WaitingForOperator
            | Self::DuplicateClaimPending
            | Self::HeldOnBadVersion
            | Self::AbandonedWhileUpdating
            | Self::CertNearExpiry
            | Self::TrustedRoot
            | Self::PrerequisiteFailed
            | Self::XcodeReleaseWaiting
            | Self::XcodeVersionTaken
            | Self::UpdatesDue
            | Self::HardwareFault
            | Self::CapacityRegressed
            | Self::StorageFailing
            | Self::UnexpectedReboot
            | Self::ServiceUnhealthy
            | Self::HostNotMonitored
            | Self::BmcMissing
            | Self::HostRefusesJobs => proto::AlertSeverity::Warning,
        }
    }

    /// Whether the alerts of the kind are noted in the rows of `alerts` over a database
    /// ([`crate::alerts::Book::over`]): the kinds before host health are, keyed by six parts
    /// that name no finding. The kinds of host health and `host_refuses_jobs` are not: a
    /// coordinator of the release before deletes the rows of the kinds it did not derive, two
    /// findings of one kind and host would share a key, and `host_refuses_jobs` is derived from
    /// what each coordinator read of the job server, which one just started has not yet read. Their
    /// alerts are first observed by the book's memory, and logged by the coordinator that first
    /// observes them.
    #[must_use]
    pub const fn noted_in_rows(self) -> bool {
        !matches!(
            self,
            Self::HardwareFault
                | Self::CapacityRegressed
                | Self::StorageFailing
                | Self::UnexpectedReboot
                | Self::ServiceUnhealthy
                | Self::ServiceCrashLoop
                | Self::HostNotMonitored
                | Self::BmcMissing
                | Self::HostRefusesJobs
        )
    }

    /// Its value in `hostkeeper.operator.v1`.
    #[must_use]
    pub const fn proto(self) -> proto::AlertKind {
        match self {
            Self::Halt => proto::AlertKind::Halt,
            Self::WaitingForOperator => proto::AlertKind::WaitingForOperator,
            Self::Duplicate => proto::AlertKind::Duplicate,
            Self::DuplicateClaimPending => proto::AlertKind::DuplicateClaimPending,
            Self::FailedCanary => proto::AlertKind::FailedCanary,
            Self::HeldOnBadVersion => proto::AlertKind::HeldOnBadVersion,
            Self::AbandonedWhileUpdating => proto::AlertKind::AbandonedWhileUpdating,
            Self::SilentHost => proto::AlertKind::SilentHost,
            Self::CertNearExpiry => proto::AlertKind::CertNearExpiry,
            Self::StoreUnreachable => proto::AlertKind::StoreUnreachable,
            Self::TrustedRoot => proto::AlertKind::TrustedRoot,
            Self::PrerequisiteFailed => proto::AlertKind::PrerequisiteFailed,
            Self::XcodeReleaseWaiting => proto::AlertKind::XcodeReleaseWaiting,
            Self::XcodeVersionTaken => proto::AlertKind::XcodeVersionTaken,
            Self::UpdatesDue => proto::AlertKind::UpdatesDue,
            Self::FailedUpdate => proto::AlertKind::FailedUpdate,
            Self::HostHalt => proto::AlertKind::HostHalt,
            Self::MaintenanceHalted => proto::AlertKind::MaintenanceHalted,
            Self::MaintenanceNotBack => proto::AlertKind::MaintenanceNotBack,
            Self::RepeatedDeferral => proto::AlertKind::RepeatedDeferral,
            Self::HardwareFault => proto::AlertKind::HardwareFault,
            Self::CapacityRegressed => proto::AlertKind::CapacityRegressed,
            Self::StorageFailing => proto::AlertKind::StorageFailing,
            Self::UnexpectedReboot => proto::AlertKind::UnexpectedReboot,
            Self::ServiceUnhealthy => proto::AlertKind::ServiceUnhealthy,
            Self::ServiceCrashLoop => proto::AlertKind::ServiceCrashLoop,
            Self::HostNotMonitored => proto::AlertKind::HostNotMonitored,
            Self::BmcMissing => proto::AlertKind::BmcMissing,
            Self::SilentWhileUpdating => proto::AlertKind::SilentWhileUpdating,
            Self::HostRefusesJobs => proto::AlertKind::HostRefusesJobs,
        }
    }
}

#[cfg(test)]
#[path = "alerts_kind_tests.rs"]
mod tests;
