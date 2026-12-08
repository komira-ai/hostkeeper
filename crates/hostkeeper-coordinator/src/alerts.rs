//! Alerts: the conditions that need a person, derived from what the coordinator holds
//! (`Alerts.List`, design section 6.7).
//!
//! The coordinator has no pager. Every condition that needs a person is derived here, one
//! derivation per kind ([`Kind`]), by [`derive`]: a pure function of the fleet, the ops state, the
//! services, what the enrollment store says ([`EnrollmentFacts`]) and the time ([`At`]). The same
//! derivation answers `Alerts.List` and writes the error log lines with an `alert=` field (each
//! kind's [`Kind::log_token`]), so the two cannot disagree: an alert is logged once when an
//! observation first finds it ([`Book`]), at the next observation after its condition appears.
//! The coordinator observes every [`OBSERVE_EVERY`] ([`observe_every`]) and at every
//! `Alerts.List`.
//!
//! A condition that ends is forgotten by the book: if it comes back it is logged again and first
//! observed anew, and a restarted coordinator observes and logs every standing condition anew. But
//! for every alert that names a host the coordinator also writes the host's log: an `alert_raised`
//! record when the alert is first observed and an `alert_cleared` record, with an info line
//! `alert=cleared`, when it ends ([`journal`]), so an alert that ended is not forgotten but
//! journaled in the host's own log.
//!
//! What each kind reads:
//! - `halt`: a halt of a service the rollout file defines (the ops state); once the coordinator
//!   holds a host group, a halt of a package in a group that lists it, the groups that share a
//!   halt named in one alert ([`crate::group_alerts`]);
//! - `waiting_for_operator`: a pending enrollment request that is no duplicate claim;
//! - `duplicate`: a host heard since the start whose identity two live daemons report (the
//!   enrollment store's mark, the same the rollout gate reads);
//! - `duplicate_claim_pending`: a pending request that is a duplicate claim, with the enrolled
//!   host it collides with when one is known (its renewal's host, or a recorded approval with its
//!   machine id or one of its universally administered MACs);
//! - `failed_canary`: a canary's failure noted by the reconcile ([`Fleet::failed_canaries`]),
//!   while its version stays marked bad; kept in memory, like the fleet's orders;
//! - `held_on_bad_version`: a held host running a version marked bad ([`crate::holds`]);
//! - `abandoned_while_updating`: an `exclude_abandon` among the changes the ops state keeps (its
//!   last 64), while the host stays excluded from the service;
//! - `silent_host`: a host heard since the start whose last heartbeat is at least
//!   `--alert-silent-host-secs` old (critical);
//! - `cert_near_expiry`: the certificate the coordinator serves its hosts (with an enrollment
//!   store), when it expires within `--alert-cert-window-secs`, or has expired;
//! - `store_unreachable`: the store's link to its database is lost (`Fleet::store_lost`); it
//!   stands until the link is back. While it stands, an enrollment store that cannot be read
//!   gives no facts rather than refusing the list, so the alert is seen;
//! - `trusted_root`: a host heard since the start whose last heartbeat said its Sigstore trusted
//!   root is stale, missing or unparseable ([`crate::trusted_root`]), one alert per host; a host
//!   whose last heartbeat said nothing of the root (unknown) raises none;
//! - `prerequisite_failed`: a host of the fleet whose last heartbeat announced
//!   `prerequisites-v1` and whose last prerequisites report ([`crate::prerequisites`]) holds a
//!   state whose status is failed, one alert per host naming each failed prerequisite
//!   with its failures in a row, its next try and its reason; it stands until the host's last
//!   report holds none;
//! - `xcode_release_waiting`: the list of Xcode releases the coordinator reads once a day
//!   ([`crate::xcode_feed`]) lists a release, no beta and no release candidate, newer than any its
//!   Xcode store holds; one alert with the release's version, until the store holds it or a newer
//!   one;
//! - `xcode_version_taken`: an upload of a second build under a version the Xcode store holds was
//!   refused ([`crate::xcode_store`]); one alert per version, until the held archive of that version
//!   is removed (the coordinator's memory, like a failed canary's);
//! - `updates_due`: one alert per host group with hosts whose kept report has updates due;
//! - `failed_update`: a host whose last report of a service is a failure of the version its group
//!   wants of it, with the report's reason, detail and try ([`failures`]), until the host reports
//!   another outcome or another version is wanted; one the coordinator retries by itself stays
//!   listed through its tries;
//! - `host_halt`: a host that holds a halt of a service of its own (its beat's `local_halt`), with
//!   its reason and when the host wrote it, stale or not ([`failures`]), until it no longer reports
//!   it;
//! - `maintenance_halted` and `maintenance_not_back`: a host whose maintenance turn is stored
//!   halted or not back ([`maintenance_alerts`]); a host rebooting in its turn raises no
//!   `silent_host`;
//! - `repeated_deferral`: a host that declined a service's desired version
//!   [`crate::defer::REPEATED_DEFERRALS`] times in a row for one reason ([`failures`]), until it
//!   updates, gives another reason or another version is wanted;
//! - `silent_while_updating`: a host whose last word of a service is an update running (or its
//!   promotion pending) and that has been silent for [`crate::silent::SILENT_UPDATE_AFTER`]: that
//!   word no longer holds its update slot or its service's rollout place ([`crate::silent`]),
//!   until the host heartbeats again;
//! - `hardware_fault`, `capacity_regressed`, `storage_failing`, `unexpected_reboot` and
//!   `bmc_missing`: each heard host's hardware event log and last health ([`log_alerts`]), one alert
//!   for each finding (the records' `code` and `subject`), named by its records in `events`, with
//!   its own severity for the first and the third and acknowledgeable by an operator; `silent_host`
//!   is critical;
//! - `service_unhealthy` and `service_crash_loop`: what each host's last gRPC heartbeat said of
//!   its managed services ([`crate::service_health`]): a service unhealthy since at least
//!   `--alert-unhealthy-secs` before (critical after 30 minutes; not in a maintenance turn of the
//!   host; one alert of the group for an outage of half or more of a group's hosts), and a service
//!   whose units restarted more than `--alert-restarts` times in 10 minutes ([`service_alerts`]).
//!   Each is joined with its likely cause, an open hardware alert of its host and boot
//!   ([`cause`]).
//! - `host_refuses_jobs`: a heard host whose refusals of the jobs that wait for it grew, read after
//!   read of the job server's metrics, over `--alert-refuses-jobs-secs` with nothing booked on it
//!   ([`crate::placements`]), naming the refusal of the most counts; until its next placement.

use std::collections::{BTreeMap, BTreeSet};
use std::convert::Infallible;
use std::sync::Arc;
use std::time::Duration;

use hostkeeper_enrollment::enroll::{RecordedApproval, RequestState, RequestView, StoreError};
use hostkeeper_enrollment::names::MacAddress;
use hostkeeper_proto::hostkeeper::agent::v1::PrerequisitesReport;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_wire::HostId;

use crate::fleet::Fleet;
use crate::holds::bad_version;
use crate::host_groups::HostGroups;
use crate::operator::Caller;
use crate::ops::{AuditEntry, Halt, HaltOrigin, OpsState};
use crate::service::Coordinator;
use crate::services::Services;

/// How often the running coordinator observes the alerts: one heartbeat interval.
pub const OBSERVE_EVERY: Duration = Duration::from_secs(15);

/// What makes an alert the same alert from one observation to the next: its kind and what it
/// concerns, each empty when it concerns none. The order of the answer.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Subject {
    /// Its kind.
    pub kind: Kind,
    /// The service.
    pub service: String,
    /// The host, by node id.
    pub host: String,
    /// The version.
    pub version: String,
    /// The pending enrollment request, by its id.
    pub request: String,
    /// The enrolled host a duplicate claim collides with.
    pub other_host: String,
    /// The host group: for the alerts that count its hosts, and for a maintenance alert the group
    /// the run took its host in.
    pub group: String,
    /// For the alerts derived from a host's log, what within its kind the alert is about: the
    /// records' `code` and `subject` (`memory_uncorrectable/DIMM D1`), and for an unexpected
    /// reboot its boot; empty for every other kind.
    pub finding: String,
}

impl Subject {
    pub(crate) fn of(kind: Kind) -> Self {
        Self {
            kind,
            service: String::new(),
            host: String::new(),
            version: String::new(),
            request: String::new(),
            other_host: String::new(),
            group: String::new(),
            finding: String::new(),
        }
    }
}

/// A condition that needs a person.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Alert {
    /// What it is about.
    pub subject: Subject,
    /// What happened and what a person does about it.
    pub message: String,
    /// What the host said of it, for the alerts of one host's update or halt.
    pub said: Said,
}

/// What a host said of the condition of its alert ([`failures`]); empty for the other kinds.
/// Not part of the alert's identity: a new try of a failed update is the same alert.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Said {
    /// The reason token of the host's failed report, or of the halt it holds.
    pub reason: String,
    /// What the host said of the failure in its report's `detail`.
    pub detail: String,
    /// The try of the order that failed (1 for the first); 0 when the host's agent names none.
    pub tries: u64,
    /// When the host wrote the halt it holds, unix seconds by its own count of its age; 0 when it
    /// says nothing of it.
    pub since_unix: u64,
    /// The alert's own severity, when it is not its kind's (`hardware_fault`, `storage_failing`).
    pub severity: Option<proto::AlertSeverity>,
    /// The ids of the log records the alert is derived from, oldest first: the first is the
    /// alert's anchor, the record an acknowledgement is about. Empty for a kind of no record.
    pub events: Vec<String>,
    /// The component of those records; empty for the host's own.
    pub component: String,
    /// Whether an operator acknowledged the alert for the boot the host is in and its severity.
    pub acknowledged: bool,
    /// When the host was last heard, unix seconds, for an alert that names a heard host; else the
    /// time of the observation. 0 for an alert [`derive`] gives directly.
    pub last_seen_unix: u64,
    /// For a service alert, the open hardware alerts of its host and boot that are its likely
    /// cause; for such a hardware alert, the service alerts it is the likely cause of; in plain
    /// words, empty for none ([`cause`]).
    pub likely_cause: String,
}

/// A pending enrollment request, as the alerts read it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Waiting {
    /// Its id, in hex.
    pub request_id: String,
    /// When the coordinator received it, unix seconds.
    pub posted_unix: u64,
    /// The host it renews, if it is a renewal.
    pub renewal_of: Option<String>,
    /// Whether it is a duplicate claim.
    pub duplicate_claim: bool,
    /// For a duplicate claim, the enrolled host it collides with, when one is known.
    pub other_host: Option<String>,
}

/// What the alerts read beyond the fleet, the ops state and the services, read once per
/// observation: what the enrollment store holds (empty for a coordinator without
/// `--enrollment-dir`), the last prerequisites report of each host, and the hardware event logs
/// and last health of the heard hosts.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct EnrollmentFacts {
    /// The pending requests, duplicate claims included.
    pub waiting: Vec<Waiting>,
    /// The hosts heard since the start that the store marks duplicate.
    pub duplicates: BTreeSet<HostId>,
    /// When the certificate the coordinator serves its hosts expires, unix seconds.
    pub server_not_after: Option<u64>,
    /// The last prerequisites report of each host that sent one ([`crate::prerequisites`]); not
    /// the store's, the coordinator's memory.
    pub prerequisites: BTreeMap<HostId, PrerequisitesReport>,
    /// The release the alert `xcode_release_waiting` names, of the list kept and the Xcode store
    /// ([`crate::xcode_feed::Xcode::release_waiting`]); none without a feed.
    pub(crate) xcode_waiting: Option<crate::xcode_feed::XcodeRelease>,
    /// The refusals of a second build under a held version that stand
    /// ([`crate::xcode_store::XcodeStore::taken`]); empty without a store.
    pub(crate) xcode_taken: Vec<crate::xcode_store::Taken>,
    /// The hosts' groups and the Macs `xcode` is due on, for `updates_due` ([`updates`]).
    pub(crate) due: updates::Due,
    /// For a coordinator with no host group, the desired version of each service that has one
    /// ([`failures`]); a group's are its own.
    pub(crate) wanted: BTreeMap<String, hostkeeper_wire::version::Version>,
    /// The hardware event logs and the last health of the heard hosts ([`log_alerts`]).
    pub(crate) health: log_alerts::HealthFacts,
    /// The hosts that stand refusing the jobs that wait for them ([`crate::placements`]).
    pub(crate) refusing: Vec<(HostId, crate::placements::Refusing)>,
}

/// When an observation is made: by the coordinator's clock (since its start, the clock the
/// fleet keeps its heartbeats by) and in unix seconds.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct At {
    /// The coordinator's clock.
    pub now: Duration,
    /// Unix seconds.
    pub unix: u64,
}

/// Every alert of `fleet`, `ops`, `services` and `enrollment` at `at`, by [`Subject`]: one
/// derivation per kind. Pure: it reads nothing else, and nothing changes.
#[must_use]
pub fn derive(
    fleet: &Fleet,
    ops: &OpsState,
    services: &Services,
    enrollment: &EnrollmentFacts,
    at: At,
    thresholds: &Thresholds,
) -> Vec<Alert> {
    derive_in(
        fleet,
        ops,
        services,
        &HostGroups::default(),
        enrollment,
        at,
        thresholds,
    )
}

/// [`derive`] for a coordinator that may hold the host groups `groups`: with none it is
/// [`derive`]; with some, the halts are the groups' ([`crate::group_alerts`]) and a package a group
/// lists is a service for the alerts that read a service's marks and hosts.
pub(crate) fn derive_in(
    fleet: &Fleet,
    ops: &OpsState,
    services: &Services,
    groups: &HostGroups,
    enrollment: &EnrollmentFacts,
    at: At,
    thresholds: &Thresholds,
) -> Vec<Alert> {
    let packages = managed(services, groups);
    let mut alerts = if groups.is_empty() {
        halts(ops, services)
    } else {
        group_alerts::halts_in(ops, groups)
    };
    alerts.extend(waiting_for_operator(enrollment));
    alerts.extend(duplicates(enrollment));
    alerts.extend(duplicate_claims(enrollment));
    alerts.extend(failed_canaries(fleet, ops, &packages));
    alerts.extend(held_on_bad_versions(fleet, ops, &packages));
    alerts.extend(abandoned(ops, &packages));
    alerts.extend(maintenance_alerts::silent_hosts(
        fleet,
        ops,
        at.now,
        thresholds.silent_after,
    ));
    alerts.extend(cert_near_expiry(
        enrollment,
        at.unix,
        thresholds.cert_window_secs,
    ));
    alerts.extend(store_unreachable(fleet));
    alerts.extend(trusted_roots(fleet));
    alerts.extend(prerequisite_alerts::prerequisite_failures(
        fleet,
        &enrollment.prerequisites,
    ));
    alerts.extend(xcode_release_waiting(enrollment));
    alerts.extend(crate::xcode_service::version_taken(&enrollment.xcode_taken));
    alerts.extend(updates::updates_due(fleet, &enrollment.due));
    let wanted = &enrollment.wanted;
    alerts.extend(failures::of_hosts(fleet, ops, services, groups, wanted, at));
    alerts.extend(maintenance_alerts::halted(ops));
    alerts.extend(maintenance_alerts::not_back(ops));
    alerts.extend(crate::silent::silent_updates(fleet, &packages, at.now));
    alerts.extend(log_alerts::derive(ops, &enrollment.health, at));
    alerts.extend(service_alerts::derive(
        ops,
        &enrollment.health,
        at,
        thresholds,
    ));
    let refusing = &enrollment.refusing;
    alerts.extend(crate::placements::refusing_hosts(fleet, refusing, at.now));
    alerts.sort_by(|a, b| a.subject.cmp(&b.subject));
    alerts.dedup_by(|a, b| a.subject == b.subject);
    cause::link(
        &mut alerts,
        &enrollment.health,
        thresholds.cause_window_secs,
    );
    alerts
}

/// What `halt` holds, as its alert says it, `there` naming where (empty, or ` there` for a host
/// group): an operator's halt holds every host; a halt a host reported holds the hosts that
/// reported it, and every host while a version it was reported at is desired
/// ([`crate::halt::HaltScope`]).
fn halt_holds(halt: &Halt, there: &str) -> String {
    if halt.origin == HaltOrigin::Operator {
        return format!("nothing is ordered for it{there} until an operator clears the halt");
    }
    format!(
        "the hosts that reported it are ordered nothing of it{there}, and no host{there} is ordered \
         a version it was reported at, until an operator clears the halt"
    )
}

/// Who raised `halt`: an operator, or the host and the check that reported it, with what the
/// host said of it (the report's `detail`, which the reader cut to `MAX_DETAIL_BYTES`) when it
/// said anything.
fn halted_by(halt: &Halt) -> String {
    if halt.origin == HaltOrigin::Operator {
        return "an operator".to_owned();
    }
    let said = halt
        .report
        .as_ref()
        .and_then(|report| report.detail.as_deref());
    match said.filter(|text| !text.is_empty()) {
        // Quoted and escaped: a quote or a line break of the hook's stays inside the alert line.
        Some(text) => format!("{}, check {} ({text:?})", halt.node_id, halt.check),
        None => format!("{}, check {}", halt.node_id, halt.check),
    }
}

/// The services the alerts read the marks and hosts of: those the rollout file defines and those a
/// host group lists.
fn managed(services: &Services, groups: &HostGroups) -> BTreeSet<String> {
    services
        .names()
        .map(str::to_owned)
        .chain(
            groups
                .0
                .values()
                .flat_map(|group| group.packages.iter().cloned()),
        )
        .collect()
}

/// `halt`: each service the rollout file defines whose halt stands.
fn halts(ops: &OpsState, services: &Services) -> Vec<Alert> {
    services
        .defs()
        .filter_map(|def| {
            let halt = ops.services.get(&def.name)?.halt.as_ref()?;
            let by = halted_by(halt);
            Some(Alert {
                subject: Subject {
                    service: def.name.clone(),
                    host: halt.node_id.clone(),
                    version: halt.target.to_string(),
                    ..Subject::of(Kind::Halt)
                },
                message: format!(
                    "{} is halted at {} by {by}: {}",
                    def.name,
                    halt.target,
                    halt_holds(halt, "")
                ),
                said: Said::default(),
            })
        })
        .collect()
}

/// `waiting_for_operator`: each pending request that is no duplicate claim.
fn waiting_for_operator(enrollment: &EnrollmentFacts) -> Vec<Alert> {
    enrollment
        .waiting
        .iter()
        .filter(|request| !request.duplicate_claim)
        .map(|request| {
            let what = request.renewal_of.as_ref().map_or_else(
                || "a host's enrollment".to_owned(),
                |host| format!("the renewal of {host}"),
            );
            Alert {
                subject: Subject {
                    host: request.renewal_of.clone().unwrap_or_default(),
                    request: request.request_id.clone(),
                    ..Subject::of(Kind::WaitingForOperator)
                },
                message: format!(
                    "request {} ({what}, received at unix {}) waits for an operator's approval",
                    request.request_id, request.posted_unix
                ),
                said: Said::default(),
            }
        })
        .collect()
}

/// `duplicate`: each host the enrollment store marks duplicate.
fn duplicates(enrollment: &EnrollmentFacts) -> Vec<Alert> {
    enrollment
        .duplicates
        .iter()
        .map(|host| Alert {
            subject: Subject {
                host: host.to_string(),
                ..Subject::of(Kind::Duplicate)
            },
            message: format!(
                "two live daemons report the identity of {host} (a cloned disk): it is ordered \
                 nothing until a new key replaces it"
            ),
            said: Said::default(),
        })
        .collect()
}

/// `duplicate_claim_pending`: each pending request that is a duplicate claim.
fn duplicate_claims(enrollment: &EnrollmentFacts) -> Vec<Alert> {
    enrollment
        .waiting
        .iter()
        .filter(|request| request.duplicate_claim)
        .map(|request| {
            let whose = request
                .other_host
                .as_ref()
                .map_or_else(|| "another host or request".to_owned(), Clone::clone);
            Alert {
                subject: Subject {
                    host: request.renewal_of.clone().unwrap_or_default(),
                    request: request.request_id.clone(),
                    other_host: request.other_host.clone().unwrap_or_default(),
                    ..Subject::of(Kind::DuplicateClaimPending)
                },
                message: format!(
                    "request {} claims an identity {whose} has: approve it only with replace, \
                     or leave it",
                    request.request_id
                ),
                said: Said::default(),
            }
        })
        .collect()
}

/// `failed_canary`: each canary failure the fleet noted whose version is still marked bad.
fn failed_canaries(fleet: &Fleet, ops: &OpsState, packages: &BTreeSet<String>) -> Vec<Alert> {
    packages
        .iter()
        .flat_map(|name| {
            let bad = ops
                .services
                .get(name)
                .map(|marks| marks.bad.as_slice())
                .unwrap_or_default();
            fleet
                .failed_canaries(name)
                .filter(|(version, _)| bad.iter().any(|b| b.as_str() == *version))
                .map(|(version, node)| Alert {
                    subject: Subject {
                        service: name.clone(),
                        host: node.to_owned(),
                        version: version.to_owned(),
                        ..Subject::of(Kind::FailedCanary)
                    },
                    message: format!(
                        "{node}, a canary of {name}, failed {version}: it is marked bad and rolled \
                         back"
                    ),
                    said: Said::default(),
                })
                .collect::<Vec<_>>()
        })
        .collect()
}

/// `held_on_bad_version`: each held host of a service that runs a version of it marked bad.
fn held_on_bad_versions(fleet: &Fleet, ops: &OpsState, packages: &BTreeSet<String>) -> Vec<Alert> {
    packages
        .iter()
        .flat_map(|name| {
            fleet
                .hosts_of(name)
                .filter_map(|(id, _)| {
                    let version = bad_version(fleet, ops, name, id)?;
                    Some(Alert {
                        subject: Subject {
                            service: name.clone(),
                            host: id.to_string(),
                            version: version.to_string(),
                            ..Subject::of(Kind::HeldOnBadVersion)
                        },
                        message: format!(
                            "an operator holds {id} on {name} {version}, which is marked bad: it is \
                             not ordered off it until the hold is released"
                        ),
                        said: Said::default(),
                    })
                })
                .collect::<Vec<_>>()
        })
        .collect()
}

/// `abandoned_while_updating`: each pair (a service the rollout file defines and a host) whose
/// last exclusion change the ops state keeps (`exclude`, `exclude_abandon` or `include`) is an
/// `exclude_abandon`, while the host is still excluded from it.
fn abandoned(ops: &OpsState, packages: &BTreeSet<String>) -> Vec<Alert> {
    // The last exclusion change of each pair the ring keeps: an abandon that a later include
    // or exclude of the pair followed no longer says why the host is excluded.
    let mut last: BTreeMap<(&str, &str), &AuditEntry> = BTreeMap::new();
    for entry in &ops.audit {
        if let ("exclude" | "exclude_abandon" | "include", Some(service), Some(node)) = (
            entry.action.as_str(),
            entry.service.as_deref(),
            entry.node_id.as_deref(),
        ) {
            last.insert((service, node), entry);
        }
    }
    last.into_iter()
        .filter(|(_, entry)| entry.action == "exclude_abandon")
        .filter_map(|((service, node), entry)| {
            packages.contains(service).then_some(())?;
            ops.excluded
                .iter()
                .any(|e| e.service == service && e.node_id == node)
                .then(|| Alert {
                    subject: Subject {
                        service: service.to_owned(),
                        host: node.to_owned(),
                        ..Subject::of(Kind::AbandonedWhileUpdating)
                    },
                    message: format!(
                        "an operator abandoned {node} while it may have been updating {service} \
                         ({}): its update slot was freed, and it stays excluded until included",
                        entry.reason.as_deref().unwrap_or("no reason")
                    ),
                    said: Said::default(),
                })
        })
        .collect()
}

/// `store_unreachable`: the store's link to its database, while it is lost.
fn store_unreachable(fleet: &Fleet) -> Option<Alert> {
    fleet.store_lost.then(|| Alert {
        subject: Subject::of(Kind::StoreUnreachable),
        message: "the session with the database is lost: nothing is ordered, a change that lowers protection is refused, and one that raises it stands in memory until the session is back".to_owned(),
        said: Said::default(),
    })
}

/// `trusted_root`: each host heard since the start whose last heartbeat said its trusted root
/// needs attention, with the reason and the age it said.
fn trusted_roots(fleet: &Fleet) -> Vec<Alert> {
    fleet
        .nodes()
        .filter_map(|(id, node)| {
            let reason = node.trusted_root.attention()?;
            let age = node
                .trusted_root
                .age_secs
                .map_or_else(|| "no age".to_owned(), |age| format!("{age} s old"));
            let then = if reason == "stale" {
                "its package checks go on, and refuse every package signed after a Sigstore key \
                 rotation the root does not hold"
            } else {
                "its package checks fail"
            };
            Some(Alert {
                subject: Subject {
                    host: id.to_string(),
                    ..Subject::of(Kind::TrustedRoot)
                },
                message: format!(
                    "{id} reports its Sigstore trusted root {reason} ({age}): {then}; update \
                     hostkeeper on it, or copy a current root to it"
                ),
                said: Said::default(),
            })
        })
        .collect()
}

/// `xcode_release_waiting`: one alert for the release the list holds that the Xcode store does not,
/// with the release's version.
fn xcode_release_waiting(enrollment: &EnrollmentFacts) -> Option<Alert> {
    let release = enrollment.xcode_waiting.as_ref()?;
    Some(Alert {
        subject: Subject {
            version: release.id.version.to_string(),
            ..Subject::of(Kind::XcodeReleaseWaiting)
        },
        message: crate::xcode_feed::waiting_message(release),
        said: Said::default(),
    })
}

/// `cert_near_expiry`: the certificate the coordinator serves its hosts, when it expires
/// before `unix` plus `window` seconds.
fn cert_near_expiry(enrollment: &EnrollmentFacts, unix: u64, window: u64) -> Vec<Alert> {
    enrollment
        .server_not_after
        .filter(|not_after| *not_after < unix.saturating_add(window))
        .map(|not_after| {
            let when = if not_after <= unix {
                format!("expired at unix {not_after}")
            } else {
                format!("expires at unix {not_after}, in {} s", not_after - unix)
            };
            Alert {
                subject: Subject::of(Kind::CertNearExpiry),
                message: format!(
                    "the certificate the coordinator serves its hosts {when}: its renewal is \
                     failing (see the coordinator's log)"
                ),
                said: Said::default(),
            }
        })
        .into_iter()
        .collect()
}

/// For a duplicate claim `view`, the enrolled host it collides with: the host it renews, else a
/// host whose recorded approval has its machine id or one of its universally administered MACs.
fn collides_with(view: &RequestView, approvals: &[RecordedApproval]) -> Option<String> {
    if let Some(host) = &view.renewal_of {
        return Some(host.to_string());
    }
    let macs: Vec<MacAddress> = view
        .claims
        .all_macs()
        .into_iter()
        .filter(MacAddress::is_universal_unicast)
        .collect();
    let machine = view.claims.machine_id.as_str();
    approvals
        .iter()
        .filter(|approval| approval.request_id != view.request_id)
        .find(|approval| {
            (!machine.is_empty() && approval.claims.machine_id == machine)
                || approval
                    .claims
                    .all_macs()
                    .iter()
                    .any(|mac| macs.contains(mac))
        })
        .map(|approval| approval.host_id.clone())
}

/// The error log line of `alert`, with its `alert=` field.
fn log(alert: &Alert) {
    let subject = &alert.subject;
    tracing::error!(
        alert = subject.kind.log_token(),
        service = %subject.service,
        node_id = %subject.host,
        version = %subject.version,
        request_id = %subject.request,
        other_host_id = %subject.other_host,
        "{}",
        alert.message
    );
}

/// `observed` as `Alerts.List` answers it.
fn alert_proto(observed: Observed) -> proto::Alert {
    let Observed { alert, first_unix } = observed;
    let subject = alert.subject;
    let severity = alert.said.severity.unwrap_or(subject.kind.severity());
    proto::Alert {
        kind: subject.kind.proto().into(),
        severity: severity.into(),
        host_id: subject.host,
        service: subject.service,
        version: subject.version,
        message: alert.message,
        first_observed_unix: first_unix,
        request_id: subject.request,
        other_host_id: subject.other_host,
        host_group: subject.group,
        reason: alert.said.reason,
        detail: alert.said.detail,
        tries: alert.said.tries,
        since_unix: alert.said.since_unix,
        last_seen_unix: alert.said.last_seen_unix,
        acknowledged: alert.said.acknowledged,
        events: alert.said.events,
        finding: subject.finding,
        likely_cause: alert.said.likely_cause,
    }
}

impl Coordinator {
    /// The same coordinator deriving its alerts with `thresholds` (`--alert-silent-host-secs`,
    /// `--alert-cert-window-secs`, `--alert-unhealthy-secs`, `--alert-restarts`,
    /// `--alert-cause-window-secs`) instead of the defaults.
    #[must_use]
    pub fn with_alert_thresholds(mut self, thresholds: Thresholds) -> Self {
        self.alerts = Book::new(thresholds);
        self
    }

    /// Observes the alerts now: notes the rebooting hosts that did not come back
    /// ([`Self::note_not_back`]), reads the enrollment store, derives every alert ([`derive`])
    /// and logs each the last observation did not find ([`Book`]); then writes the raising and
    /// the clearing of the alerts of hosts to the hosts' logs ([`journal`]), and cordons for
    /// repair the hosts of the alerts that cordon ([`repair`]).
    ///
    /// # Errors
    /// [`StoreError`]: the enrollment store could not be read; nothing is noted or logged.
    pub fn observe_alerts(&self) -> Result<Vec<Observed>, StoreError> {
        self.note_not_back();
        let mut health = log_alerts::HealthFacts::default();
        let observed = self.alerts.observe_with(|| {
            let (alerts, unix, facts) = self.find_alerts_with_facts()?;
            health = facts;
            Ok::<_, StoreError>((alerts, unix))
        })?;
        self.journal_alerts(&observed, &health);
        self.cordon_for_repair(&observed, &health);
        Ok(observed)
    }

    /// Every alert now, with the unix second it was found at; nothing noted or logged.
    pub(crate) fn find_alerts(&self) -> Result<(Vec<Alert>, u64), StoreError> {
        self.find_alerts_with_facts()
            .map(|(alerts, unix, _)| (alerts, unix))
    }

    /// [`Self::find_alerts`], with the facts of host health it read.
    fn find_alerts_with_facts(
        &self,
    ) -> Result<(Vec<Alert>, u64, log_alerts::HealthFacts), StoreError> {
        let heard: Vec<HostId> = self
            .lock_fleet()
            .nodes()
            .map(|(id, _)| id.clone())
            .collect();
        let enrollment = match self.enrollment_facts(&heard) {
            Ok(facts) => facts,
            // The alert that says the database is lost is not hidden by it.
            Err(why) if self.lock_fleet().store_lost => {
                tracing::warn!(%why, "the enrollment store is not read while the database is lost");
                EnrollmentFacts::default()
            }
            Err(why) => return Err(why),
        };
        let enrollment = EnrollmentFacts {
            health: self.health_facts(&heard),
            prerequisites: self.prerequisites.reports(),
            xcode_waiting: self.xcode.release_waiting(),
            xcode_taken: self.xcode_taken(),
            due: self.due_facts(),
            refusing: self.refusing_hosts(),
            wanted: self
                .desired
                .all()
                .into_iter()
                .map(|(name, want)| (name, want.version))
                .collect(),
            ..enrollment
        };
        let at = At {
            now: (self.clock)(),
            unix: self.ops.unix_now(),
        };
        let ops = self.ops.state();
        let fleet = self.lock_fleet();
        let mut alerts = derive_in(
            &fleet,
            &ops,
            &self.services,
            &self.desired.host_groups(),
            &enrollment,
            at,
            &self.alerts.thresholds,
        );
        log_alerts::stamp_last_seen(&mut alerts, &fleet, at);
        Ok((alerts, at.unix, enrollment.health))
    }

    /// `Alerts.List`: every alert now, as an observation finds it ([`Self::observe_alerts`]).
    /// Changes nothing but the book of alerts. Over a database it writes nothing: each alert's
    /// first observed second is read from the rows the job `alerts` writes, and an alert the job
    /// has not noted yet is first observed now and not logged here.
    ///
    /// # Errors
    /// `unauthorized`, `forbidden`, `store_failed` (the enrollment store could not be read).
    pub fn list_alerts(
        &self,
        caller: &Caller,
        _request: proto::ListAlertsRequest,
    ) -> Result<proto::ListAlertsResponse, proto::AlertsRefusal> {
        caller.operator()?;
        let observed = self.alerts.list_with(|| self.find_alerts()).map_err(|why| {
            tracing::error!(%why, "the alerts could not be listed: the enrollment store could not be read");
            proto::AlertsRefusal::StoreFailed
        })?;
        Ok(proto::ListAlertsResponse {
            alerts: observed.into_iter().map(alert_proto).collect(),
        })
    }

    /// What the enrollment store says that the alerts read, of the hosts `heard`: nothing
    /// without one.
    fn enrollment_facts(&self, heard: &[HostId]) -> Result<EnrollmentFacts, StoreError> {
        let Some(enrollment) = self.enrollment() else {
            return Ok(EnrollmentFacts::default());
        };
        let store = enrollment.store();
        let pending = store.pending()?;
        let approvals = if pending
            .iter()
            .any(|view| view.state == RequestState::DuplicateClaim)
        {
            store.recorded_approvals()?
        } else {
            Vec::new()
        };
        let waiting = pending
            .iter()
            .map(|view| {
                let duplicate_claim = view.state == RequestState::DuplicateClaim;
                Waiting {
                    request_id: view.request_id.to_hex(),
                    posted_unix: view.posted_unix,
                    renewal_of: view.renewal_of.as_ref().map(ToString::to_string),
                    duplicate_claim,
                    other_host: duplicate_claim
                        .then(|| collides_with(view, &approvals))
                        .flatten(),
                }
            })
            .collect();
        Ok(EnrollmentFacts {
            waiting,
            duplicates: heard
                .iter()
                .filter(|host| enrollment.is_duplicate(host))
                .cloned()
                .collect(),
            server_not_after: Some(enrollment.server_certificate().not_after),
            ..EnrollmentFacts::default()
        })
    }
}

/// Observes the alerts of `coordinator` every `interval`, for as long as the future is polled:
/// the first look one `interval` after the start. An observation that cannot read the
/// enrollment store is logged at error. It never returns.
pub async fn observe_every(coordinator: Arc<Coordinator>, interval: Duration) -> Infallible {
    let mut ticks = tokio::time::interval(interval);
    ticks.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    ticks.tick().await;
    loop {
        ticks.tick().await;
        // The enrollment store's request files are read here, on the runtime, as `Alerts.List`
        // reads them.
        if let Err(why) = coordinator.observe_alerts() {
            tracing::error!(%why, "the alerts could not be observed: the enrollment store could not be read");
        }
    }
}

#[cfg(test)]
#[path = "alerts_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "alerts_book_tests.rs"]
mod book_tests;

#[cfg(test)]
#[path = "alerts_coordinator_tests.rs"]
mod coordinator_tests;

#[cfg(test)]
#[path = "alerts_xcode_tests.rs"]
mod xcode_tests;

#[path = "group_alerts.rs"]
mod group_alerts;

#[path = "alerts_maintenance.rs"]
mod maintenance_alerts;

#[path = "alerts_prerequisites.rs"]
mod prerequisite_alerts;

#[path = "alerts_book.rs"]
mod book;

#[path = "alerts_kind.rs"]
mod kind;

pub use kind::Kind;

#[path = "alerts_failures.rs"]
mod failures;

#[cfg(test)]
#[path = "alerts_failures_tests.rs"]
mod failures_tests;

pub use book::{Book, Observed};

#[path = "alerts_rows.rs"]
mod rows;

#[path = "alerts_updates.rs"]
pub(crate) mod updates;

#[path = "alerts_health.rs"]
pub mod health;

#[path = "alerts_log.rs"]
pub(crate) mod log_alerts;

#[path = "alerts_journal.rs"]
mod journal;

#[path = "alerts_repair.rs"]
pub(crate) mod repair;

#[path = "alerts_services.rs"]
mod service_alerts;

#[path = "alerts_cause.rs"]
mod cause;

#[path = "alerts_thresholds.rs"]
mod thresholds;

pub use thresholds::{
    AlertFlags, DEFAULT_CAUSE_WINDOW_SECS, DEFAULT_CERT_WINDOW_SECS, DEFAULT_RESTARTS,
    DEFAULT_SILENT_HOST_SECS, DEFAULT_UNHEALTHY_SECS, Thresholds,
};

#[cfg(test)]
#[path = "alerts_rowless_tests.rs"]
mod rowless_tests;
