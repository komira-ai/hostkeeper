//! What a stand-in host says in a heartbeat, and how to read what the coordinator answers: the
//! services a host reports ([`Runs`]), the whole heartbeat ([`Daemon`]), and the order of an
//! answer ([`said`]).
//!
//! A [`Daemon`] announces the features a real daemon announces over gRPC, lists `hostkeeper`
//! itself running, and lists the installer `tarball`, which is the installer of the entries
//! [`super::releases`] builds. A service it runs is installed with that installer unless a test
//! says otherwise: the coordinator orders a host that runs a service the entry of the installer
//! the host runs it with.

use hostkeeper_proto::hostkeeper::agent::v1 as agent;

/// The installer of the entries [`super::releases`] builds, and so the one a stand-in daemon lists
/// and runs its services with.
pub const INSTALLER: &str = "tarball";

/// The package every host group lists first, which each host runs.
pub const SELF: &str = "hostkeeper";

/// The features a real daemon announces over gRPC before the coordinator has advertised any
/// (`hostkeeper-link`'s `ANNOUNCED`).
pub const FEATURES: [&str; 11] = [
    "deferred-v1",
    "halt-v1",
    "heartbeat-v2",
    "forced-v1",
    "order-v1",
    "verdict-acks-v1",
    "grpc-v1",
    "install-v1",
    "abort-v1",
    "clear-record-v1",
    "target-v1",
];

/// The feature a daemon announces to be sent the `maintain` order and to have its maintenance
/// report read.
pub const MAINTENANCE_V1: &str = "maintenance-v1";

/// What a host says of one service in a heartbeat: its name, the version it runs, its health and,
/// as a test sets them, an update under way, a deferral, a halt or the verdict of its last update.
#[derive(Clone, Debug)]
pub struct Runs {
    /// The service's name.
    pub name: String,
    /// The version the host runs (for a service reported absent, the one it was ordered).
    pub version: String,
    /// Its health.
    pub health: agent::Health,
    /// The installer the host installed it with; none: from archives.
    pub installer: Option<String>,
    /// The target of the update under way.
    pub updating: Option<String>,
    /// The update the host declined for its moment.
    pub deferred: Option<agent::DeferredReport>,
    /// The halt the host holds of the service.
    pub local_halt: Option<agent::LocalHalt>,
    /// The verdict of the last update the host ran.
    pub last_update: Option<agent::UpdateResult>,
    /// The drift its installer found.
    pub drift: Option<agent::DriftReport>,
}

impl Runs {
    /// `name` running `version`, healthy, installed with [`INSTALLER`].
    pub fn new(name: &str, version: &str) -> Self {
        Self {
            name: name.to_owned(),
            version: version.to_owned(),
            health: agent::Health::Healthy,
            installer: Some(INSTALLER.to_owned()),
            updating: None,
            deferred: None,
            local_halt: None,
            last_update: None,
            drift: None,
        }
    }

    /// `name` installed at `target` and never run: what a host that was ordered the install and
    /// has not taken it reports.
    pub fn absent(name: &str, target: &str) -> Self {
        Self::new(name, target).health(agent::Health::Absent)
    }

    /// The same service with the health `health`.
    pub fn health(mut self, health: agent::Health) -> Self {
        self.health = health;
        self
    }

    /// The same service reported unhealthy.
    pub fn unhealthy(self) -> Self {
        self.health(agent::Health::Unhealthy)
    }

    /// The same service installed with `installer` (none: run from archives).
    pub fn installed_with(mut self, installer: Option<&str>) -> Self {
        self.installer = installer.map(str::to_owned);
        self
    }

    /// The same service with an update to `target` under way.
    pub fn updating(mut self, target: &str) -> Self {
        self.updating = Some(target.to_owned());
        self
    }

    /// The same service with the update to `target` declined for `reason` (a token), to be
    /// ordered again after `retry_after_secs`.
    pub fn deferred(mut self, target: &str, reason: &str, retry_after_secs: u64) -> Self {
        self.deferred = Some(agent::DeferredReport {
            target: target.to_owned(),
            reason: reason.to_owned(),
            retry_after_secs,
        });
        self
    }

    /// The same service held on a halt of `reason` (a token) under the halt generation
    /// `generation`.
    pub fn local_halt(mut self, reason: &str, generation: u64) -> Self {
        self.local_halt = Some(agent::LocalHalt {
            reason: Some(reason.to_owned()),
            generation,
            age_secs: None,
        });
        self
    }

    /// The same service whose last update, to `target`, failed in `phase` with the check or
    /// cause `reason` (a token), the blame on the release.
    pub fn failed_update(mut self, target: &str, phase: agent::FailurePhase, reason: &str) -> Self {
        self.last_update = Some(agent::UpdateResult {
            target: target.to_owned(),
            outcome: agent::Outcome::Failed as i32,
            phase: phase as i32,
            class: agent::FailureClass::Release as i32,
            reason: reason.to_owned(),
            ..agent::UpdateResult::default()
        });
        self
    }

    /// The same service whose last update, to `target`, ended in a halt of the check `check`
    /// (a token): the report that makes the coordinator halt the service. A host that also holds
    /// the halt reports [`Runs::local_halt`] too.
    pub fn halted_at(self, target: &str, check: &str) -> Self {
        self.failed_update(target, agent::FailurePhase::Halt, check)
    }

    /// The same service whose last update, to `target`, succeeded.
    pub fn updated_to(mut self, target: &str) -> Self {
        self.last_update = Some(agent::UpdateResult {
            target: target.to_owned(),
            outcome: agent::Outcome::Succeeded as i32,
            ..agent::UpdateResult::default()
        });
        self
    }

    /// The entry of the heartbeat.
    pub fn beat(&self) -> agent::ServiceBeat {
        agent::ServiceBeat {
            name: self.name.clone(),
            version: self.version.clone(),
            health: self.health as i32,
            last_update: self.last_update.clone(),
            updating: self.updating.clone(),
            deferred: self.deferred.clone(),
            installer: self.installer.clone(),
            drift: self.drift.clone(),
            local_halt: self.local_halt.clone(),
            ..agent::ServiceBeat::default()
        }
    }
}

/// What a stand-in host's daemon says in a heartbeat.
#[derive(Clone, Debug)]
pub struct Daemon {
    /// The platform its releases are built for.
    pub platform: agent::Platform,
    /// The features it announces.
    pub features: Vec<String>,
    /// The installers it lists.
    pub installers: Vec<String>,
    /// The services it lists, in order.
    pub services: Vec<Runs>,
    /// The maintenance report it sends, with `maintenance-v1` announced.
    pub maintenance: Option<agent::MaintenanceReport>,
}

impl Daemon {
    /// A daemon of `platform` that announces [`FEATURES`], lists [`INSTALLER`] and runs
    /// `hostkeeper` 1.0 and nothing else.
    pub fn new(platform: agent::Platform) -> Self {
        Self {
            platform,
            features: FEATURES.iter().map(|f| (*f).to_owned()).collect(),
            installers: vec![INSTALLER.to_owned()],
            services: vec![Runs::new(SELF, "1.0").installed_with(None)],
            maintenance: None,
        }
    }

    /// [`Daemon::new`] on `linux-x86_64`.
    pub fn linux() -> Self {
        Self::new(agent::Platform::LinuxX8664)
    }

    /// [`Daemon::new`] on `darwin-arm64`, a Mac.
    pub fn mac() -> Self {
        Self::new(agent::Platform::DarwinArm64)
    }

    /// The same daemon running `one`, which takes the place of the entry of the same name.
    pub fn running(mut self, one: Runs) -> Self {
        match self.services.iter_mut().find(|s| s.name == one.name) {
            Some(held) => *held = one,
            None => self.services.push(one),
        }
        self
    }

    /// The same daemon listing no service called `name`.
    pub fn without(mut self, name: &str) -> Self {
        self.services.retain(|s| s.name != name);
        self
    }

    /// The same daemon listing no service at all.
    pub fn running_nothing(mut self) -> Self {
        self.services.clear();
        self
    }

    /// The same daemon also announcing the feature `name`.
    pub fn feature(mut self, name: &str) -> Self {
        if !self.features.iter().any(|f| f == name) {
            self.features.push(name.to_owned());
        }
        self
    }

    /// The same daemon announcing every feature it announced but `name`: a daemon of a release
    /// that does not know the feature.
    pub fn without_feature(mut self, name: &str) -> Self {
        self.features.retain(|f| f != name);
        self
    }

    /// The same daemon listing exactly `installers`.
    pub fn installers(mut self, installers: &[&str]) -> Self {
        self.installers = installers.iter().map(|i| (*i).to_owned()).collect();
        self
    }

    /// The same daemon sending `report` as its maintenance report, and announcing
    /// [`MAINTENANCE_V1`].
    pub fn maintenance(mut self, report: agent::MaintenanceReport) -> Self {
        self.maintenance = Some(report);
        self.feature(MAINTENANCE_V1)
    }

    /// The heartbeat as `Coordinator.Heartbeat` carries it.
    pub fn request(&self) -> agent::HeartbeatRequest {
        agent::HeartbeatRequest {
            platform: self.platform as i32,
            agent: Some(agent::AgentInfo {
                name: "hostkeeper".to_owned(),
                version: "0.5.0".to_owned(),
            }),
            features: self.features.clone(),
            installers: self.installers.clone(),
            services: self.services.iter().map(Runs::beat).collect(),
            maintenance: self.maintenance.clone(),
            ..agent::HeartbeatRequest::default()
        }
    }
}

/// What an order says: its verb, the service it names and its version, each as the verb gives it.
/// Verbs: `update`, `install`, `force_rollback` and `force` name a service and a version;
/// `uninstall`, `abort` and `clear_record` a service and no version (empty); `clear_halt` a
/// service and the clear generation as the version; `maintain` no service (empty) and the run id
/// as the version.
pub type Said = (&'static str, String, String);

/// What the order of `response` says, if it carries one. Every verb of an order is read; none
/// panics.
pub fn said(response: &agent::HeartbeatResponse) -> Option<Said> {
    use agent::order::Verb;
    let verb = response.order.as_ref()?.verb.as_ref()?;
    Some(match verb {
        Verb::Update(o) => ("update", o.service.clone(), o.version.clone()),
        Verb::Install(o) => ("install", o.service.clone(), o.version.clone()),
        Verb::ForceRollback(o) => ("force_rollback", o.service.clone(), o.version.clone()),
        Verb::Force(o) => ("force", o.service.clone(), o.version.clone()),
        Verb::Uninstall(o) => ("uninstall", o.service.clone(), String::new()),
        Verb::Abort(o) => ("abort", o.service.clone(), String::new()),
        Verb::ClearHalt(o) => (
            "clear_halt",
            o.service.clone(),
            o.halt_generation.to_string(),
        ),
        Verb::ClearRecord(o) => ("clear_record", o.service.clone(), String::new()),
        Verb::Maintain(o) => ("maintain", String::new(), o.run_id.clone()),
    })
}

/// The `maintain` order of `response`, if that is its order.
pub fn maintain_of(response: &agent::HeartbeatResponse) -> Option<&agent::Maintain> {
    match response.order.as_ref()?.verb.as_ref()? {
        agent::order::Verb::Maintain(maintain) => Some(maintain),
        _ => None,
    }
}
