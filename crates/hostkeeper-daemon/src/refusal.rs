//! Why the daemon did not run an order, or stopped without a verdict: one token of a closed set.
//!
//! A token is 1 to 64 bytes of `[a-z0-9_]`, the token grammar of the protobuf files
//! (`UpdateResult.reason` in `hostkeeper/agent/v1/agent.proto`). The set is closed: a later verb
//! adds its own variants here, and the heartbeat loop maps them onto the wire in one table.

use hostkeeper_config::manifest::{Class, ManifestRefusal};
use hostkeeper_placed::PlacedError;

/// Why an order was refused or stopped.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Refusal {
    /// The order is malformed: no verb, no try, or a field that breaks its grammar. Refused
    /// before any lock is taken.
    InvalidOrder,
    /// The verb is not built into this daemon. Every verb of design section 4.1 is built now; the
    /// token stays in the closed set.
    NotImplemented,
    /// Another package's order of the service is unfinished, or holds the service's lock.
    Busy,
    /// The service is held by a halt until `clear_halt`.
    Halted,
    /// The service's held halt generation cannot be read: no order runs for it until it can.
    HaltUnreadable,
    /// The order has the try of the service's last order and other fields.
    TryConflict,
    /// The order's try is below the try of the service's last order.
    StaleTry,
    /// An `update` to a version below the one the service runs.
    BelowRunning,
    /// The package's manifest is refused: its name or version is not the order's, or it breaks a
    /// rule of the manifest.
    ManifestMismatch,
    /// The package needs a newer hostkeeper than this daemon (`min_hostkeeper`).
    DaemonTooOld,
    /// The release channel has no such package.
    /// The daemon produces it no more (it stages from the host's package manager); the token
    /// stays in the closed set.
    PackageNotFound,
    /// The package's bytes are not the digest the order names.
    DigestMismatch,
    /// The package cannot be staged: the disk is full.
    NoSpace,
    /// The package could not be fetched, verified or unpacked for another reason.
    PackageFailed,
    /// The service's step record cannot be read: no order runs for it until it can.
    RecordUnreadable,
    /// The service's step record was written by a newer daemon, and is never changed.
    RecordNewer,
    /// A file of the daemon (the step record, the params file, a service directory) could not
    /// be read or written.
    StoreFailed,
    /// A release on the host cannot be read now: the release the order replaces, or the staged
    /// one when its check fails with an I/O error.
    ReleaseUnreadable,
    /// The step launcher failed; the step is left `running` in the record and a resend resumes it.
    LauncherFailed,
    /// The dead-man could not stop a step at its bound: the service stays locked. A `force` that
    /// could not stop the running step of its service ends with it too.
    Unstopped,
    /// A `force` of the service `hostkeeper`, which updates itself by its own path (a
    /// `force_rollback` of it is a hand-over to the version it names).
    SelfService,
    /// An `install` of a service that has a release installed (`current` names one).
    AlreadyInstalled,
    /// An `update` or `force_rollback` of a service with no release installed.
    NotInstalled,
    /// A `force` of a service whose first install is under way.
    Installing,
    /// An order of a service whose uninstall is unfinished (its tombstone in `placed.json`
    /// stands), other than the uninstall itself.
    Uninstalling,
    /// An `uninstall` the installed release has no way to run: its manifest has no
    /// `[hook.timeout_secs] uninstall`, or the service is `hostkeeper` itself, which the package
    /// manager removes. Refused before anything changes.
    UninstallUnsupported,
    /// A `current` or `previous` of the service is not a link to a version beside it.
    PathConflict,
    /// `placed.json` could not be read or written, or `current`, `previous` or a directory of
    /// the service could not be made or removed.
    LinkFailed,
    /// An `update` of the service `hostkeeper` while its local list of bad versions
    /// (`<state-dir>/hostkeeper/bad-versions`) cannot be read: no self-update runs until it can.
    BadVersionsUnreadable,
    /// The release index or the package could not be downloaded, or the host could not write it
    /// down for a reason other than a full disk.
    /// The daemon produces it no more (it stages from the host's package manager); the token
    /// stays in the closed set.
    FetchFailed,
    /// The attestation bundle could not be downloaded, or the verifier could not run or ran out
    /// of time.
    /// The daemon produces it no more (it stages from the host's package manager); the token
    /// stays in the closed set.
    AttestationUnavailable,
    /// The package is not attested by the trusted signer.
    /// The daemon produces it no more (it stages from the host's package manager); the token
    /// stays in the closed set.
    NotAttested,
    /// The archive breaks a bound or a shape rule of design section 5.5.
    BadArchive,
    /// The version is on the host already and is not what its seal says, or was sealed for
    /// another archive.
    ArtifactChanged,
    /// The release index is not the index of the version asked for.
    /// The daemon produces it no more (it stages from the host's package manager); the token
    /// stays in the closed set.
    IndexInvalid,
    /// The release index received does not have the SHA-256 the order names for it; it is
    /// refused before it is read.
    /// The daemon produces it no more (it stages from the host's package manager); the token
    /// stays in the closed set.
    IndexDigestMismatch,
    /// The release index lists no package for this host's platform.
    /// The daemon produces it no more (it stages from the host's package manager); the token
    /// stays in the closed set.
    NoPackageForPlatform,
    /// The order's version is a name the package directory holds for itself.
    ReservedVersion,
    /// The order's version is too long for the names the package directory derives from it.
    VersionTooLong,
    /// The archive, the staging directory or a seal cannot be read or written right now, for a
    /// reason other than a full disk.
    PackageIoError,
    /// On macOS, the check of the staged tree (quarantine attribute, code signature) cannot be
    /// made now: the package is not judged, and the order is tried again later.
    VerifyUnavailable,
    /// The order's entry is not sound: its digest is not the order's `package_digest`, or a
    /// location of its artifact or attestation breaks the grammar of a store name or of a
    /// locator. Refused before anything is fetched.
    OrderInvalid,
    /// The entry's installer is not one this daemon lists. Reported as a deferral, not a
    /// refusal: the coordinator's copy of the list can be one restart stale.
    InstallerNotListed,
    /// The entry is of a repository installer and names no repository: only a coordinator that
    /// dropped the field sends it. Reported as a deferral, not a refusal: the coordinator is
    /// upgraded by its operator and the next order is judged again.
    CoordinatorTooOld,
    /// The entry's manifest breaks a rule of its installer. Refused before anything is fetched.
    ManifestInvalid,
    /// The host's `stores.toml` defines no store a location of the entry names, and no store is
    /// a mirror.
    /// The daemon produces it no more (it stages from the host's package manager); the token
    /// stays in the closed set.
    NoStore,
    /// Every source that answered gave other bytes than the entry names, and only mirrors did.
    /// The daemon produces it no more (it stages from the host's package manager); the token
    /// stays in the closed set.
    StoreDigestMismatch,
    /// `abort` of a service with no running step and none that could not be stopped: nothing is
    /// written.
    NothingRunning,
    /// `clear_record` of a step record that reads, is absent, or is of a newer schema: only a
    /// corrupt record is cleared.
    RecordReads,
    /// `clear_halt` with a halt generation not above the one the service is held under: nothing
    /// is written.
    StaleHaltGeneration,
    /// A `maintain` `RETRY` or `PUT_BACK` of a turn that is not halted: no record, the record of
    /// another order or run, or a turn that runs, waits for a reboot or has ended. Nothing runs
    /// and nothing is written.
    NotHalted,
    /// The service is pinned ([`crate::pin`]): an order that would change what it runs is
    /// deferred until `hostkeeper unpin`, or a `force` to the pinned version, clears the pin.
    /// Reported as a deferral, never a failure.
    Pinned,
    /// The service's pin cannot be read: it is held as if pinned, and reported as a deferral.
    PinUnreadable,
    /// `hostkeeper activate` (or `pin`) of a version the host does not keep whole: there is no
    /// directory and seal of it, so nothing is fetched and nothing changes.
    NotKept,
    /// A `restart` could not stop or start a run unit: the units it had restarted before stay as
    /// they are, and the detail names the unit that failed.
    RestartFailed,
}

impl Refusal {
    /// Every refusal, in the order of the enum.
    pub const ALL: [Refusal; 55] = [
        Refusal::InvalidOrder,
        Refusal::NotImplemented,
        Refusal::Busy,
        Refusal::Halted,
        Refusal::HaltUnreadable,
        Refusal::TryConflict,
        Refusal::StaleTry,
        Refusal::BelowRunning,
        Refusal::ManifestMismatch,
        Refusal::DaemonTooOld,
        Refusal::PackageNotFound,
        Refusal::DigestMismatch,
        Refusal::NoSpace,
        Refusal::PackageFailed,
        Refusal::RecordUnreadable,
        Refusal::RecordNewer,
        Refusal::StoreFailed,
        Refusal::ReleaseUnreadable,
        Refusal::LauncherFailed,
        Refusal::Unstopped,
        Refusal::SelfService,
        Refusal::AlreadyInstalled,
        Refusal::NotInstalled,
        Refusal::Installing,
        Refusal::Uninstalling,
        Refusal::UninstallUnsupported,
        Refusal::PathConflict,
        Refusal::LinkFailed,
        Refusal::BadVersionsUnreadable,
        Refusal::FetchFailed,
        Refusal::AttestationUnavailable,
        Refusal::NotAttested,
        Refusal::BadArchive,
        Refusal::ArtifactChanged,
        Refusal::IndexInvalid,
        Refusal::IndexDigestMismatch,
        Refusal::NoPackageForPlatform,
        Refusal::ReservedVersion,
        Refusal::VersionTooLong,
        Refusal::PackageIoError,
        Refusal::VerifyUnavailable,
        Refusal::OrderInvalid,
        Refusal::InstallerNotListed,
        Refusal::CoordinatorTooOld,
        Refusal::ManifestInvalid,
        Refusal::NoStore,
        Refusal::StoreDigestMismatch,
        Refusal::NothingRunning,
        Refusal::RecordReads,
        Refusal::StaleHaltGeneration,
        Refusal::NotHalted,
        Refusal::Pinned,
        Refusal::PinUnreadable,
        Refusal::NotKept,
        Refusal::RestartFailed,
    ];

    /// The token.
    pub const fn token(self) -> &'static str {
        match self {
            Refusal::InvalidOrder => "invalid_order",
            Refusal::NotImplemented => "not_implemented",
            Refusal::Busy => "busy",
            Refusal::Halted => "halted",
            Refusal::HaltUnreadable => "halt_unreadable",
            Refusal::TryConflict => "try_conflict",
            Refusal::StaleTry => "stale_try",
            Refusal::BelowRunning => "below_running",
            Refusal::ManifestMismatch => "manifest_mismatch",
            Refusal::DaemonTooOld => "daemon_too_old",
            Refusal::PackageNotFound => "package_not_found",
            Refusal::DigestMismatch => "digest_mismatch",
            Refusal::NoSpace => "no_space",
            Refusal::PackageFailed => "package_failed",
            Refusal::RecordUnreadable => "record_unreadable",
            Refusal::RecordNewer => "record_newer",
            Refusal::StoreFailed => "store_failed",
            Refusal::ReleaseUnreadable => "release_unreadable",
            Refusal::LauncherFailed => "launcher_failed",
            Refusal::Unstopped => "unstopped",
            Refusal::SelfService => "self_service",
            Refusal::AlreadyInstalled => "already_installed",
            Refusal::NotInstalled => "not_installed",
            Refusal::Installing => "installing",
            Refusal::Uninstalling => "uninstalling",
            Refusal::UninstallUnsupported => "uninstall_unsupported",
            Refusal::PathConflict => "path_conflict",
            Refusal::LinkFailed => "link_failed",
            Refusal::BadVersionsUnreadable => "bad_versions_unreadable",
            Refusal::FetchFailed => "fetch_failed",
            Refusal::AttestationUnavailable => "attestation_unavailable",
            Refusal::NotAttested => "not_attested",
            Refusal::BadArchive => "bad_archive",
            Refusal::ArtifactChanged => "artifact_changed",
            Refusal::IndexInvalid => "index_invalid",
            Refusal::IndexDigestMismatch => "index_digest_mismatch",
            Refusal::NoPackageForPlatform => "no_package_for_platform",
            Refusal::ReservedVersion => "reserved_version",
            Refusal::VersionTooLong => "version_too_long",
            Refusal::PackageIoError => "io_error",
            Refusal::VerifyUnavailable => "verify_unavailable",
            Refusal::OrderInvalid => "order_invalid",
            Refusal::InstallerNotListed => "installer_not_listed",
            Refusal::CoordinatorTooOld => "coordinator_too_old",
            Refusal::ManifestInvalid => "manifest_invalid",
            Refusal::NoStore => "no_store",
            Refusal::StoreDigestMismatch => "store_digest_mismatch",
            Refusal::NothingRunning => "nothing_running",
            Refusal::RecordReads => "record_reads",
            Refusal::StaleHaltGeneration => "stale_halt_generation",
            Refusal::NotHalted => "not_halted",
            Refusal::Pinned => "pinned",
            Refusal::PinUnreadable => "pin_unreadable",
            Refusal::NotKept => "not_kept",
            Refusal::RestartFailed => "restart_failed",
        }
    }
}

impl From<&ManifestRefusal> for Refusal {
    /// `daemon_too_old` for a manifest that needs a newer daemon (class `Environment`),
    /// `manifest_mismatch` for every other refusal: the tokens [`ManifestRefusal::reason`] gives.
    fn from(refusal: &ManifestRefusal) -> Refusal {
        match refusal.class() {
            Class::Environment => Refusal::DaemonTooOld,
            Class::Release => Refusal::ManifestMismatch,
        }
    }
}

impl From<&PlacedError> for Refusal {
    /// `path_conflict` for a `current` or `previous` that is not a link to a version beside it,
    /// and `link_failed` for every failure of the host.
    fn from(error: &PlacedError) -> Refusal {
        match error {
            PlacedError::PathConflict { .. } => Refusal::PathConflict,
            _ => Refusal::LinkFailed,
        }
    }
}
